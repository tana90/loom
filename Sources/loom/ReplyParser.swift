import Foundation
import MLXLMCommon

/// Takes a reply apart while the model writes it: into text, thoughts and calls of tools.
struct ReplyParser {
    /// What the model has written so far, without the token that stopped it.
    private(set) var tokens: [Int] = []
    private let tokenizer: any Tokenizer
    private let reasoning: (config: ReasoningConfig, primedInside: Bool)?
    private let mayCallTools: Bool
    private let toolNames: [String]
    private let emit: (ChatEvent) -> Void
    private var parser: TextToolTokenLoopHandler
    private var calls: [ToolCall.Function] = []
    private var firstCallID: String?

    init(
        for request: ChatRequest, after prompt: [Int], in context: ModelContext,
        emit: @escaping (ChatEvent) -> Void
    ) {
        let configuration = context.configuration
        tokenizer = context.tokenizer
        mayCallTools = request.mayCallTools
        toolNames = (request.tools ?? []).compactMap { tool in
            guard case .object(let function)? = tool["function"], case .string(let name)? = function["name"]
            else { return nil }
            return name
        }
        self.emit = emit
        reasoning = configuration.reasoningConfig.map { config in
            let isReasoning = ReasoningEventEmitter.promptEndsInsideReasoning(
                promptTokens: prompt.map { max($0, 0) }, config: config, tokenizer: context.tokenizer)
            return (config: config, primedInside: isReasoning)
        }
        let tools = request.tools?.map { tool in tool.mapValues { $0.plainValue { $0 } } }
        parser = TextToolTokenLoopHandler(
            tokenizer: tokenizer,
            stopStrings: configuration.effectiveStopStrings.union(request.stop?.values ?? []),
            format: configuration.toolCallFormat ?? .json,
            // Only calls to declared tools are accepted. With tool_choice "none" the tools stay in the
            // prompt anyway: without them it would begin differently and the cache would be lost.
            tools: mayCallTools ? tools ?? [] : [],
            reasoning: reasoning)
    }

    /// Whether the prompt has already opened a thought, which the reply goes on with.
    var beginsInThought: Bool { reasoning?.primedInside == true }

    /// Tokens that also end the reply, because of the way the model writes its calls.
    var stopTokens: Set<Int> { parser.additionalStopTokenIDs }

    /// A turn that called tools, and the id of its first call.
    var turn: (id: String, reply: CachedPrompt.Reply)? {
        guard let firstCallID else { return nil }
        var (thought, text) = ("", text)
        if let reasoning, reasoning.primedInside, let end = text.range(of: reasoning.config.endDelimiter) {
            thought = String(text[..<end.lowerBound])
            text = String(text[end.upperBound...])
        }
        return (firstCallID, CachedPrompt.Reply(thought: thought, text: text, calls: calls))
    }

    private var text: String { tokenizer.decode(tokenIds: tokens, skipSpecialTokens: false) }

    /// Returns false when the reply ends here.
    mutating func read(_ token: Int) throws -> Bool {
        tokens.append(token)
        var parts: [Generation] = []
        let next = parser.onToken(token, logProbabilities: nil) { part in
            parts.append(part)
            return true
        }
        try send(parts)
        if case .stop = next { return false }
        return true
    }

    /// Ends the thought, as if the model had come to this by itself. Returns false when it has already done
    /// so.
    mutating func endThought() throws -> Bool {
        guard let end = reasoning?.config.endDelimiter, !text.contains(end) else { return false }
        // Without the part about checking, the 35B knew an answer and went on checking it for 13 steps. But
        // what it only remembers has to be checked.
        let next =
            mayCallTools
            ? "If a tool has shown me the answer, I write it now, without checking any of it again. "
                + "Otherwise I take the one step that is missing."
            : "I answer now."
        let ending = "\n\nI have thought about this long enough. \(next)\n\(end)"
        for token in tokenizer.encode(text: ending, addSpecialTokens: false) {
            _ = try read(token)
        }
        return true
    }

    /// Nothing more comes. `stop` is the token that says so, if there was one.
    mutating func end(with stop: Int?) throws {
        var parts: [Generation] = []
        let collect: (sending Generation) -> Bool = { part in
            parts.append(part)
            return true
        }
        if let stop, parser.receivesStopTokens {
            _ = parser.onStopToken(stop, logProbabilities: nil, emit: collect)
        }
        _ = parser.onGenerationEnd(emit: collect)
        try send(parts)
    }

    private mutating func send(_ parts: [Generation]) throws {
        for part in parts {
            switch part {
            // The line break between two calls isn't text for the user.
            case .chunk(let text) where !calls.isEmpty && text.allSatisfy(\.isWhitespace): break
            case .chunk(let text): emit(.text(text))
            case .reasoning(let text): emit(.reasoning(text))
            case .toolCall(let call):
                let sent = try ChatResponse.ToolCall(call, index: calls.count)
                firstCallID = firstCallID ?? sent.id
                calls.append(call.function)
                emit(.toolCall(sent))
            case .rejectedToolCall(let call):
                emit(.malformedCall(call.rawTextPreview, problem: problem(with: call)))
            case .info, .steering: break
            }
        }
    }

    /// The library doesn't tell which name was wrong, nor which ones there are.
    private func problem(with call: RejectedToolCall) -> String {
        guard mayCallTools, call.reason == .undeclaredTool, let name = call.toolName else {
            return call.detail ?? call.reason.rawValue
        }
        return "There is no tool called \(name.prefix(40)). There are \(toolNames.joined(separator: ", "))."
    }
}
