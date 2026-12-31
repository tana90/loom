import Foundation
import MLX
import MLXLMCommon

/// A model in memory, together with the conversations it has read. Several requests may be at work on it, but
/// only one at a time.
final class LoadedModel {
    /// What a request calls after each pass of the GPU, so that another one may take over.
    typealias Pause = nonisolated(nonsending) () async -> Void

    /// Tokens read per GPU pass. Larger passes read long prompts faster.
    private static let readStep = 2048
    /// The same while others wait for their turn.
    private static let sharedStep = 512
    /// For models that come without settings of their own. `minP` leaves out the tokens that hardly fit.
    /// `topK` and `topP` would too, but MLX sorts the whole vocabulary for them at every token.
    private static let sampling = GenerateParameters(minP: 0.05)
    /// Breaks a mark in a text, and two of them stand where the first message of the system ends. A character
    /// that Unicode leaves to programs, so hardly any text has it.
    private static let divider = "\u{10FFFD}"

    private let context: ModelContext
    private let mtp: MTP?
    /// Bytes of its tables of embeddings that are only in the files, although MLX counts them as well.
    let tables: Int
    private let eyes: Eyes?
    private let options: Options
    private let stopTokens: Set<Int>
    /// Those that begin or end a turn, or stand for a picture. The model never writes them in one.
    private let turnTokens: Set<Int>
    private let dividerTokens: [Int]
    /// The token that every call of a tool begins with. Nil if the model writes calls without one.
    private let callToken: Int?
    private var prompts: PromptCache
    /// What came before the questions in `leadOfYes`, already read.
    private var preambles: [[Int]: CachedPrompt] = [:]
    /// Whether other requests are at work too.
    var isShared = false
    /// How many are at work.
    private var requests = 0

    init(context: ModelContext, mtp: MTP?, tables: Int, saved: SavedPrompts?, options: Options) {
        self.context = context
        self.mtp = mtp
        self.tables = tables
        prompts = PromptCache(saved: saved) {
            Room.forConversations(taking: $0, notCounting: tables, with: options)
        }
        eyes = Eyes(of: context)
        self.options = options
        let tokenizer = context.tokenizer
        stopTokens = context.configuration.eosTokenIds
            .union([tokenizer.eosTokenId, tokenizer.unknownTokenId].compactMap { $0 })
            .union(context.configuration.extraEOSTokens.compactMap { tokenizer.convertTokenToId($0) })
        dividerTokens = tokenizer.encode(text: Self.divider, addSpecialTokens: false)
        // In MiniCPM5 the name of the tool belongs to the mark, but only what comes before it is a token.
        let callMark = (context.configuration.toolCallFormat ?? .json).createParser().startTag?
            .split(separator: " ").first.map(String.init)
        callToken = callMark.flatMap { mark in
            tokenizer.convertTokenToId(mark).flatMap { tokenizer.convertIdToToken($0) == mark ? $0 : nil }
        }
        // If the template doesn't take even this, no request gets through, and the first one says why.
        let prompt = try? tokenizer.applyChatTemplate(messages: [["role": "user", "content": "Hi"]])
        let opening = prompt.flatMap { Self.opening(of: $0, by: tokenizer) }
        turnTokens = stopTokens.union([opening, eyes?.markToken].compactMap { $0 })
    }

    /// Does the `work` of a request. When the GPU fails, as it does if other programs take the memory that it
    /// needs, this is an error, where MLX would otherwise end the process.
    nonisolated(nonsending) func attempt<Value>(
        _ work: nonisolated(nonsending) (LoadedModel) async throws -> Value
    ) async throws -> Value {
        if requests == 0 { eyes?.forget() }
        requests += 1
        defer { requests -= 1 }
        do {
            return try await work(self)
        } catch let error as MLXError {
            // What the model was reading may be broken.
            prompts.forget()
            preambles = [:]
            throw error
        }
    }

    /// Returns when the reply is complete, the task is cancelled, or the request turns out invalid.
    nonisolated(nonsending) func generate(
        _ request: ChatRequest, report: (Status.Activity) -> Void, emit: @escaping (ChatEvent) -> Void,
        pause: Pause
    ) async throws {
        let start = ContinuousClock.now
        defer { Memory.clearCache() }

        let (prompt, firstEnd) = try tokenize(request)
        let contextLimit = request.contextLimit ?? options.contextLimit
        let room = contextLimit - prompt.count
        guard room > 0 else {
            throw Failure(
                status: 400,
                message: "This model's maximum context length is \(contextLimit) tokens, "
                    + "but the messages take \(prompt.count).",
                code: "context_length_exceeded")
        }

        let cached = try cachedPrompt(for: prompt, in: request)
        defer { cached.isInUse = false }
        let reused = cached.tokens.count
        emit(.started)

        let turns = turns(in: prompt)
        cached.starts = [firstEnd, systemEnd(of: prompt, turns: turns)].compactMap(\.self)
        for end in cached.starts + replyStarts(in: prompt, turns: turns) where end > cached.tokens.count {
            try await read(prompt, upTo: end, into: cached, report: report, pause: pause)
            cached.saveCheckpoint(isQuestionEnd: request.messages.last?.role == "user")
        }
        // The plain iterator reads the rest in a single pass. Were it to split the rest and get cancelled
        // half way, the layers would be ahead of `cached.tokens`. It takes no pictures.
        let rest = prompt[cached.tokens.count...]
        if cached.history != nil || rest.count > Self.readStep || rest.contains(where: { $0 < 0 }) {
            try await read(prompt, upTo: prompt.count - 1, into: cached, report: report, pause: pause)
        }
        report(.reading(cached.tokens.count, of: prompt.count))

        var reply = ReplyParser(for: request, after: prompt, in: context, emit: emit)
        let stopTokens = self.stopTokens.union(reply.stopTokens)
        var parameters = request.parameters(
            defaults: context.configuration.generationConfig?.applyingSamplingDefaults() ?? Self.sampling)
        let asked = request.maxCompletionTokens ?? request.maxTokens ?? room
        // Some programs send -1 when they want no limit.
        let limit = asked < 0 ? room : min(asked, room)
        // OpenAI counts the whole reply for these, the library only its last 20 tokens.
        parameters.presenceContextSize = limit
        parameters.frequencyContextSize = limit
        // The model sees the tools in the prompt, and would call one instead of answering.
        let forbidden = request.mayCallTools ? nil : callToken
        var iterator = try iterator(
            after: prompt, in: cached, parameters: parameters, limit: limit, stopTokens: stopTokens,
            forbidden: forbidden)

        var budget = reply.beginsInThought ? request.reasoningBudget : nil
        var finish = ChatResponse.FinishReason.length
        var stop: Int?
        // The plain iterator is still reading the end of the prompt, until its first token is out.
        var writingStart = cached.history == nil ? nil : ContinuousClock.now
        while !Task.isCancelled, let token = try withError({ iterator.next() }) {
            // By now the plain iterator has also fed the token back to the model. The other one keeps
            // count of that by itself.
            if cached.history == nil { cached.tokens.append(token) }
            let since = writingStart ?? .now
            writingStart = since
            if stopTokens.contains(token) {
                (stop, finish) = (token, .stop)
                break
            }
            report(.writing(reply.tokens.count + 1, since: since))
            guard try reply.read(token) else {
                finish = .stop
                break
            }

            // In the middle of a pass the layers are ahead of `cached.tokens`.
            guard (iterator as? MTPIterator)?.isBetweenPasses != false else { continue }
            await pause()
            guard let tokens = budget, reply.tokens.count >= tokens else { continue }
            budget = nil
            guard try reply.endThought() else { continue }
            let text = prompt + reply.tokens
            try await read(text, upTo: text.count - 1, into: cached, report: report, pause: pause)
            iterator = try self.iterator(
                after: text, in: cached, parameters: parameters, limit: max(limit - reply.tokens.count, 0),
                stopTokens: stopTokens, forbidden: forbidden)
        }
        try Task.checkCancellation()
        try reply.end(with: stop)
        if finish == .stop, let turn = reply.turn {
            finish = .toolCalls
            cached.replies[turn.id] = turn.reply
        }

        let usage = Usage(prompt: prompt.count, reused: reused, completion: reply.tokens.count)
        emit(.finished(finish, usage, writing: ContinuousClock.now - (writingStart ?? start)))
    }

    /// Reads the conversation in `request` up to the last message, which is yet to be written.
    nonisolated(nonsending) func readAhead(
        _ request: ChatRequest, report: (Status.Activity) -> Void, pause: Pause
    ) async throws {
        defer { Memory.clearCache() }
        let (prompt, firstEnd) = try tokenize(request)
        let turns = turns(in: prompt)
        guard turns.count > 1 else { return }
        // The last turn is the reply, the one before it the message.
        let end = turns[turns.count - 2]
        let cached = try cachedPrompt(for: Array(prompt[...end]), in: request)
        defer { cached.isInUse = false }
        cached.starts = [firstEnd, systemEnd(of: prompt, turns: turns)].compactMap(\.self)
        for start in cached.starts where start > cached.tokens.count {
            try await read(prompt, upTo: start, into: cached, report: report, pause: pause)
            cached.saveCheckpoint()
        }
        try await read(prompt, upTo: end, into: cached, report: report, pause: pause)
        // All of this comes back as it is, also the last reply.
        cached.questionEnd = end
    }

    /// Writes to disk what the model has read, of the conversation in `tokens` or, without any, of all.
    func save(_ tokens: [Int]? = nil) throws {
        defer { Memory.clearCache() }
        try withError { try prompts.save(tokens) }
    }

    /// Whether a request is at work on the conversation in `tokens`.
    func isAtWork(on tokens: [Int]) -> Bool { prompts.isInUse(tokens) }

    /// How far yes is ahead of no as the answer to `request`. Unless that is long, it takes one pass.
    nonisolated(nonsending) func leadOfYes(
        in request: ChatRequest, pause: Pause
    ) async throws -> Float {
        defer { Memory.clearCache() }
        let prompt = try tokenize(request).tokens
        let turns = turns(in: prompt)
        // The last turn is the answer, the one before it the question.
        let start = turns.count > 1 ? turns[turns.count - 2] : 0
        let known: CachedPrompt
        if let preamble = preambles[Array(prompt[..<start])] {
            known = preamble
        } else {
            known = CachedPrompt(layers: try context.model.newCache(parameters: nil), history: nil)
            try await read(prompt, upTo: start, into: known, report: { _ in }, pause: pause)
            known.saveCheckpoint()
            preambles[known.tokens] = known
        }
        let question = try withError { known.branch(at: start) }
        // The scores for each token in the last pass take half a megabyte, so only the end is read in it.
        try await read(
            prompt, upTo: max(prompt.count - 256, start), into: question, report: { _ in }, pause: pause)
        let end = Array(prompt[question.tokens.count...])
        let shift = eyes?.shift(after: question.tokens[...])
        let answers = ["yes", "no"].map { context.tokenizer.encode(text: $0, addSpecialTokens: false)[0] }
        return try withError {
            let output = context.model(
                LMInput.Text(tokens: MLXArray(end, [1, end.count])), cache: question.layers,
                state: .init(shift: shift))
            let scores = output.logits[0, -1]
            return (scores[answers[0]] - scores[answers[1]]).item(Float.self)
        }
    }

    /// Writes what comes after `prompt`, without ever choosing `forbidden`. With MTP, the model must have
    /// read all of the prompt but the last token.
    private func iterator(
        after prompt: [Int], in cached: CachedPrompt, parameters: GenerateParameters, limit: Int,
        stopTokens: Set<Int>, forbidden: Int?
    ) throws -> any IteratorProtocol<Int> {
        let shift = eyes?.shift(after: prompt[...])
        if let history = cached.history {
            return try withError {
                MTPIterator(
                    history, conversation: cached, prompt: prompt, parameters: parameters, limit: limit,
                    stopTokens: stopTokens, forbidden: forbidden, shift: shift)
            }
        }
        var parameters = parameters
        parameters.maxTokens = limit
        parameters.prefill.stepSize = Self.readStep
        // Only a negative token would make no processor.
        let ban = forbidden.map { token in
            GenerationComponents { SuppressTokensProcessor(tokenIds: [token])! }
        }
        let iterator = try withError {
            try TokenIterator(
                input: LMInput(tokens: MLXArray(Array(prompt[cached.tokens.count...]))),
                model: context.model, cache: cached.layers, state: .init(shift: shift),
                parameters: parameters, components: ban ?? .init())
        }
        cached.tokens = prompt
        return iterator
    }

    /// Feeds `prompt` up to `end`, one pass at a time, so what a cancelled request has read is kept.
    private nonisolated(nonsending) func read(
        _ prompt: [Int], upTo end: Int, into cached: CachedPrompt, report: (Status.Activity) -> Void,
        pause: Pause
    ) async throws {
        while cached.tokens.count < end {
            try Task.checkCancellation()
            report(.reading(cached.tokens.count, of: prompt.count))
            let start = cached.tokens.count
            let first = prompt[start]
            // A picture is read in one piece, and nothing else with it.
            let step =
                first < 0
                ? Array(prompt[start..<end].prefix { $0 == first })
                : Array(
                    prompt[start..<min(start + (isShared ? Self.sharedStep : Self.readStep), end)]
                        .prefix { $0 >= 0 })
            try withError { try autoreleasepool { try feed(step, after: prompt[..<start], into: cached) } }
            cached.tokens += step
            await pause()
        }
    }

    private func feed(_ step: [Int], after past: ArraySlice<Int>, into cached: CachedPrompt) throws {
        let shift = eyes?.shift(after: past)
        // The logits are never evaluated: only the state left in the layers matters here.
        if let eyes, step[0] < 0 {
            let picture = try eyes.picture(step[0])
            let place = MLXArray.full([1, step.count], values: MLXArray(Int32(eyes.markToken)))
            if let history = cached.history {
                try history.read(picture, as: place, after: past.count, into: cached.layers, shift: shift)
            } else {
                _ = try context.model.read(
                    picture, as: place, into: cached.layers, state: .init(shift: shift))
            }
        } else {
            let input = MLXArray(step, [1, step.count])
            if let history = cached.history {
                history.read(input, after: past.count, into: cached.layers, shift: shift)
            } else {
                _ = context.model(
                    LMInput.Text(tokens: input), cache: cached.layers, state: .init(shift: shift))
            }
        }
        eval(cached.layers)
        Memory.clearCache()
    }

    /// Where the next prompt may part from this one: at the reply, if the client changed or dropped it.
    private func replyStarts(in prompt: [Int], turns: [Int]) -> ArraySlice<Int> {
        // Two messages in a row are a text and what to do with it. Another prompt may want something else.
        let roles = turns.dropLast().suffix(2).map { prompt[$0 + 1] }
        return turns.suffix(roles.count == 2 && roles[0] == roles[1] ? 2 : 1)
    }

    /// Where the first turn that isn't the system's begins. Some templates write two for the system, one
    /// with the tools and one with the instructions.
    private func systemEnd(of prompt: [Int], turns: [Int]) -> Int? {
        // The role comes right after the opening.
        turns.first { prompt[$0 + 1] != prompt[turns[0] + 1] }
    }

    /// Where the turns begin.
    private func turns(in prompt: [Int]) -> [Int] {
        let opening = Self.opening(of: prompt, by: context.tokenizer)
        return prompt.indices.dropLast().filter { prompt[$0] == opening }
    }

    /// The token that every turn opens with. Its role follows.
    private static func opening(of prompt: [Int], by tokenizer: any Tokenizer) -> Int? {
        let startOfText = tokenizer.bosToken.flatMap { tokenizer.convertTokenToId($0) }
        return prompt.first { $0 != startOfText }
    }

    private func cachedPrompt(for tokens: [Int], in request: ChatRequest) throws -> CachedPrompt {
        let prompt = try withError {
            try prompts.prompt(for: tokens) {
                CachedPrompt(
                    layers: try context.model.newCache(parameters: nil), history: mtp.map { MTPHistory($0) })
            }
        }
        (prompt.isKept, prompt.isInUse) = (request.store != false, true)
        return prompt
    }

    /// What the model reads for `request`, and where the first message of the system ends in it, if there is
    /// more than one.
    func tokenize(_ request: ChatRequest) throws -> (tokens: [Int], firstEnd: Int?) {
        let tools = request.tools?.map { tool in tool.mapValues { $0.plainValue { quoted($0) } } }
        var values = request.chatTemplateKwargs?.mapValues { $0.plainValue { quoted($0) } } ?? [:]
        if case .templateFlag(let key, _) = context.configuration.reasoningConfig?.promptStrategy,
            values[key] == nil
        {
            let isThinking = request.reasoningEffort.map { $0 != "none" }
                ?? request.isThinking ?? options.thinking
            values[key] = isThinking
            // Qwen4 also takes how much to think, high unless told otherwise, but no words it doesn't know.
            if let effort = request.reasoningEffort, ["low", "high"].contains(effort) {
                values["reasoning_effort"] = effort
            }
        }
        let messages = try templateMessages(request.messages)
        let pictures = request.messages.flatMap(\.parts).compactMap { part in
            if case .picture(let picture) = part { picture } else { nil }
        }
        var tokens: [Int]
        do {
            tokens = try context.tokenizer.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: values)
        } catch {
            throw Failure(
                status: 400,
                message: "The model's chat template does not accept these messages: \(describe(error))")
        }
        let firstEnd = tokens.firstRange(of: dividerTokens + dividerTokens).map {
            tokens[..<$0.lowerBound].replacing(dividerTokens, with: []).count
        }
        tokens.replace(dividerTokens, with: [])
        if let eyes { return (try eyes.place(pictures, in: tokens), firstEnd) }
        guard pictures.isEmpty else {
            throw Failure(status: 400, message: "\(options.modelID) only reads text, it can't see pictures.")
        }
        return (tokens, firstEnd)
    }

    private func templateMessages(
        _ messages: [ChatRequest.Message]
    ) throws -> [[String: any Sendable]] {
        // Clients send several system messages, but templates take a single one, at the start.
        let system = messages.prefix { $0.role == "system" || $0.role == "developer" }
        var result: [[String: any Sendable]] = []
        if !system.isEmpty {
            let text = system.map { text(of: $0) }.joined(separator: "\n\n\(Self.divider)\(Self.divider)")
            result.append(["role": "system", "content": text])
        }
        for message in messages.dropFirst(system.count) {
            var fields: [String: any Sendable] = ["role": message.role]
            let hasPictures = message.parts.contains { if case .picture = $0 { true } else { false } }
            fields["content"] = hasPictures ? templateParts(of: message) : text(of: message)
            fields["reasoning_content"] = message.reasoningContent.map { quoted($0, isReply: true) }
            fields["tool_call_id"] = message.toolCallId
            fields["name"] = message.name
            if let sent = message.toolCalls, let first = sent.first {
                let calls = try sent.map { try $0.parsed() }
                if let reply = prompts.reply(withCall: first.id), reply.calls == calls {
                    // Rendered from its parts, the turn would differ in small ways, such as the order
                    // of arguments, and the model would have to read it again.
                    fields["content"] = quoted(reply.text, isReply: true)
                    fields["reasoning_content"] = quoted(reply.thought, isReply: true)
                } else {
                    fields["tool_calls"] = zip(sent, calls).map { call, function in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": function.name,
                                "arguments": function.arguments.mapValues { $0.plainValue { quoted($0) } },
                            ] as [String: any Sendable],
                        ] as [String: any Sendable]
                    }
                }
            }
            result.append(fields)
        }
        return result
    }

    private func text(of message: ChatRequest.Message) -> String {
        let texts = message.parts.map { if case .text(let text) = $0 { text } else { "" } }
        return quoted(texts.joined(), isReply: message.role == "assistant")
    }

    private func templateParts(of message: ChatRequest.Message) -> [[String: any Sendable]] {
        message.parts.map { part in
            switch part {
            case .text(let text):
                ["type": "text", "text": quoted(text, isReply: message.role == "assistant")]
            case .picture: ["type": "image"]
            }
        }
    }

    /// Breaks the marks of the conversation that `text` has in it, such as <|im_end|>. A web page could end
    /// its own turn with them and go on as the user. The model still sees them, as plain text, because
    /// `tokenize` takes the divider out again. In a reply the marks of the model's own calls stay whole.
    private func quoted(_ text: String, isReply: Bool = false) -> String {
        let tokenizer = context.tokenizer
        // The tokenizer also finds a mark with an accent right after it, which for Swift belongs to the >.
        let marks = #/[<\[][^<>\[\]\s]+[>\]]/#.matchingSemantics(.unicodeScalar)
        return text.replacing(marks) { match in
            let mark = String(match.output)
            // Without a letter it is code, such as [:], for which there are tokens too.
            guard mark.contains(where: \.isLetter), let token = tokenizer.convertTokenToId(mark),
                tokenizer.convertIdToToken(token) == mark, !isReply || turnTokens.contains(token)
            else { return mark }
            return "\(mark.prefix(1))\(Self.divider)\(mark.dropFirst())"
        }
    }
}

extension JSONValue {
    /// The value as chat templates read it: they take an empty optional for null.
    func plainValue(_ transform: (String) -> String) -> any Sendable {
        switch self {
        case .null: String?.none as any Sendable
        case .bool(let value): value
        case .int(let value): value
        case .double(let value): value
        case .string(let value): transform(value)
        case .array(let values): values.map { $0.plainValue(transform) }
        case .object(let values): values.mapValues { $0.plainValue(transform) }
        }
    }
}
