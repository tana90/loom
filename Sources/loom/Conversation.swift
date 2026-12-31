import Foundation
import MLXLMCommon

/// A message, as OpenAI's API takes it.
struct Message: Codable, Sendable {
    let role: String
    var content: String
    var reasoningContent: String?
    var toolCalls: [ChatResponse.ToolCall]?
    var toolCallId: String?
    /// Pictures that come before the text.
    var images: [Data]?
    /// Whether loom wrote it in the user's name, or asked for it.
    var isFromLoom: Bool?
    /// Whether the user wrote it in the middle of the work.
    var isAside: Bool?
}

/// How much the model thinks before each step.
enum Effort: String, CaseIterable {
    case low, high, off

    /// Tokens of thought. The 35B needs about 18 seconds for 800 and 45 to 65 for 2,000, and longer thoughts
    /// mostly go round in circles. With 500, 47 of 192 thoughts in real work were cut, and with 300 it mixed
    /// up the stations of a metro line.
    var budget: Int { self == .high ? 2000 : 800 }
}

/// A conversation with the model. Its replies are shown in the terminal while it writes them.
@MainActor
final class Conversation {
    private struct Request: Encodable {
        let messages: [Message]
        let tools: [JSONValue]
        var toolChoice: String?
        var reasoningEffort: String
        var reasoningBudget: Int
        var maxTokens: Int
        // The settings that Qwen4 comes with let Chinese words into every fourth reply in Romanian.
        let temperature = 0.6
        let topP = 1
        let topK = 0
        let minP = 0.1
        /// False when nothing comes after the reply, so that it takes no room on disk.
        var store: Bool
    }

    struct Reply: Sendable {
        var calls: [ChatResponse.ToolCall] = []
        var text = ""
        /// Why nothing can be done with it, and what the model should do instead.
        var problem: String?
        var tokens = 0
        var seconds = 0.0
    }

    private nonisolated static let asideStart = "The user writes in the middle of your work: "
    /// Has the model write as the user, and not offer its own help.
    private static let guessRequest = """
        [The user has read this and will now write to you again. Guess what: write up to three messages that \
        they may send you next, the likeliest first, each on a line of its own and in at most 8 words. Write \
        them in the user's language and as the user, so as an order or a question to you, never as an offer \
        or a question of yours. Take only what follows from this conversation and what you can do here, and \
        nothing that is done already. No numbers, no quotes, nothing before or after them. If nothing is \
        likely, such as after small talk, write only the word none. Don't go on with the work and don't call \
        tools.]
        """
    /// What a summary consists of, taken over from opencode. In free text the model left out what it had to
    /// go on from.
    private static let summaryFormat = """
        ## Objective
        - what the user wants, in one or two sentences

        ## Requirements
        - what they asked for in particular: wishes, limits, how it has to be

        ## Decisions
        - what was decided, and why

        ## Work State
        ### Completed
        - what is done
        ### Active
        - what is being done, and how far it got
        ### Blocked
        - what stands in the way, and why

        ## Next Move
        1. the next actions, in order

        ## Relevant Files
        - path: why it matters; at most 15, the most important first

        ## Important Context
        - facts that the work needs and that are hard to find again
        """
    /// For what loom itself asks, with the thoughts before it, because the user has to wait for both.
    private static let answerLimit = 3072

    private let engine: SharedEngine
    private var tools: [JSONValue]
    private let limit: Int
    /// Each is a message of its own. What never changes is in the first one, because the model goes on from
    /// its end in every new conversation.
    private var instructions: [String]
    private var messages: [Message]
    /// What the messages begin with, once they got too long. Asked to sum up an older summary too, the model
    /// leaves some of it out.
    private var summaries: [String] = []
    private var reading: Task<Void, any Error>?
    /// Tokens that the model has to keep in mind, new messages estimated.
    private(set) var size = 0
    /// About simple things the model thinks only for a sentence, and without that it miscounts and writes
    /// code that doesn't build.
    var effort = Effort.high
    private var isThinking: Bool { effort != .off }
    /// Tokens of thought before each step, if not those of `effort`.
    var reasoningBudget: Int?
    /// Tokens of a reply, with the thoughts. A longer one is most likely the same lines over and over.
    var replyLimit = 16_384
    /// Whether the disk keeps what the model has read of it.
    var isStored = true

    init(engine: SharedEngine, instructions: [String], tools: [JSONValue], limit: Int) {
        self.engine = engine
        self.tools = tools
        self.instructions = instructions
        messages = Self.system(instructions)
        self.limit = limit
    }

    private static func system(_ instructions: [String]) -> [Message] {
        instructions.map { Message(role: "system", content: $0) }
    }

    /// Tokens for the messages. The rest of the model's memory is for a reply and for what the tools return.
    private var room: Int { limit * 3 / 4 }
    /// How much of that room is taken. When all of it is, the conversation gets shortened.
    var fullness: Double { min(Double(size) / Double(room), 1) }
    /// The summaries that messages were replaced by. Empty if none were.
    var past: String { summaries.joined(separator: "\n\nLater:\n\n") }
    /// Whether a tool may still return something, which rarely takes more than an eighth of the memory. A
    /// summary has to fit after that.
    var canTakeResult: Bool { size < limit * 4 / 5 }
    /// Characters that surely fit in one result, as hardly any token has fewer than two.
    var resultLimit: Int { max(limit * 9 / 10 - size, 0) * 2 }

    func add(_ message: Message) {
        messages.append(message)
        size += Self.size(of: message)
    }

    /// Forgets the last reply. The model doesn't have to read anything again for that, as the engine keeps
    /// what it knew at the end of the request.
    func takeBackReply() {
        size -= Self.size(of: messages.removeLast())
    }

    /// Adds what the user writes in the middle of the work. After a message of the user, the model would have
    /// to read all it did for the request again, so for the model it comes from a tool.
    func add(aside text: String) {
        add(Message(role: "tool", content: Self.asideStart + text, isAside: true))
    }

    /// What the user wrote, without what the model was told about it.
    nonisolated static func aside(in message: Message) -> String {
        String(message.content.dropFirst(asideStart.count))
    }

    /// Whether `text` most likely leaves no room for a reply and for what the tools return.
    func isCrowded(with text: String = "") -> Bool {
        size + Self.size(of: text) > room
    }

    /// Every digit is a token, and of other characters at most every second one.
    private static func size(of text: String) -> Int {
        let digits = text.utf8.count { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        return digits + (text.utf8.count - digits) / 2
    }

    private static func size(of message: Message) -> Int {
        let calls = message.toolCalls?.map(\.function.arguments).joined() ?? ""
        return size(of: message.content + calls) + (message.images?.count ?? 0) * Eyes.tokenLimit
    }

    private static func size(of messages: some Sequence<Message>) -> Int {
        messages.reduce(0) { $0 + size(of: $1) }
    }

    /// Begins anew, with other instructions if there are any.
    func clear(with new: [String]? = nil) {
        reading?.cancel()
        instructions = new ?? instructions
        messages = Self.system(instructions)
        summaries = []
        size = 0
    }

    /// Takes other instructions. In a conversation that has begun the model would have to read everything
    /// again, so there it is only told `change`, until the conversation starts anew or gets shortened.
    func replaceInstructions(with new: [String], change: String) {
        if !hasBegun { return clear(with: new) }
        instructions = new
        add(Message(role: "user", content: change, isFromLoom: true))
    }

    /// Whether the model has to see to go on with it.
    var hasPictures: Bool { messages.contains { $0.images?.isEmpty == false } }

    /// Takes the instructions and the tools for another model, which has to read everything anyway.
    func change(instructions new: [String], tools: [JSONValue]) {
        instructions = new
        self.tools = tools
        messages = Self.system(new) + messages.drop { $0.role == "system" }
    }

    /// Leaves the engine free for something else.
    func stopReading() {
        reading?.cancel()
    }

    /// What the user has asked for, the last thing at the end.
    var requests: [String] {
        messages.filter { $0.role == "user" && $0.isFromLoom != true }.map(\.content)
    }

    /// What the model said last to the user.
    var lastAnswer: String? {
        messages.last { $0.role == "assistant" && $0.isFromLoom != true && !$0.content.isEmpty }?.content
    }

    /// What was said before the last answer, from the request before `request` on, with so many characters of
    /// each text. Without that nobody else knows what is meant by "the second one".
    func talk(about request: String, limit: Int) -> String {
        let said = messages.filter { message in
            !message.content.isEmpty
                && (message.isAside == true
                    || message.isFromLoom != true && ["user", "assistant"].contains(message.role))
        }.dropLast()
        // It isn't there any more once the conversation was shortened in the middle of the work.
        let current = said.lastIndex { $0.role == "user" && $0.content == request }
        let start = current.flatMap { said[..<$0].lastIndex { $0.role == "user" } ?? $0 } ?? 0
        let texts = said[start...].map { message in
            message.isAside == true
                ? "Asked: \(Self.aside(in: message).prefix(limit))"
                : "\(message.role == "user" ? "Asked" : "Answer"): \(message.content.prefix(limit))"
        }
        return ((current == nil ? ["Asked: \(request.prefix(limit))"] : []) + texts)
            .joined(separator: "\n\n")
    }

    /// Whether there is more than the instructions.
    private var hasBegun: Bool { messages.last?.role != "system" }

    /// What there is to keep of the conversation. Nil before it has begun.
    func session(in folder: URL) -> Session? {
        guard hasBegun else { return nil }
        return Session(folder: folder.path, messages: messages, summaries: summaries, size: size)
    }

    /// Goes on with another conversation. With other instructions the model would have to read all of it
    /// again, so it keeps those that it began with and is told `news`. Without news it gets the current ones.
    func resume(_ session: Session, news: String?) {
        clear()
        summaries = session.summaries
        size = session.size
        let old = session.messages.prefix { $0.role == "system" }
        if news != nil { messages = Array(old) }
        messages += session.messages.dropFirst(old.count)
        // Loom was ended in the middle of these.
        for call in messages.last?.toolCalls ?? [] {
            let text = "Loom was closed before the result came. First see how far it got."
            add(Message(role: "tool", content: text, toolCallId: call.id))
        }
        guard let news, old.map(\.content) != instructions else { return }
        add(Message(role: "user", content: news, isFromLoom: true))
    }

    /// Has the engine write to disk what the model has read, for the next start of loom.
    func save() async throws {
        reading?.cancel()
        // The engine may still be busy with the instructions. If nothing was asked, that isn't worth a wait.
        guard engine.status.withLock({ $0.total }) > 0 else { return }
        try await engine.save(soFar())
    }

    /// Has the model read the conversation while the user writes, so that the next reply starts sooner.
    func readAhead() throws {
        let (engine, prompt) = (engine, try soFar())
        // Off the main thread, which waits for the user. An error will come back with the next reply.
        reading = Task.detached { try await engine.readAhead(prompt) }
    }

    /// The conversation up to the message that the user is going to write.
    private func soFar() throws -> Data {
        try JSON.encode(
            request(for: messages + [Message(role: "user", content: "")], isThinking: isThinking))
    }

    /// Shows the model's reply and adds it to the messages, unless it has no end. When cancelled, it keeps
    /// what was written.
    func reply(mayCallTools: Bool) async throws -> Reply {
        try await reply(isThinking: isThinking, mayCallTools: mayCallTools)
    }

    private func reply(isThinking: Bool, mayCallTools: Bool) async throws -> Reply {
        var request = request(for: messages, isThinking: isThinking)
        if !mayCallTools { request.toolChoice = "none" }
        var message = Message(role: "assistant", content: "")
        var reply = Reply()
        var isCut = false
        var isCircling = false
        var lastText = ContinuousClock.now
        var lastThought: ContinuousClock.Instant?
        do {
            isCircling = try await Terminal.showing {
                if let lastThought, ContinuousClock.now - lastThought < .seconds(1) {
                    // The window has a line for the thought itself.
                    return Terminal.window == nil ? "thinking" : nil
                }
                return self.status(since: lastText)
            } during: {
                try await generate(request) { event in
                    switch event {
                    case .started: break
                    case .reasoning(let text):
                        message.reasoningContent = (message.reasoningContent ?? "") + text
                        Terminal.think(text)
                        lastThought = .now
                    case .text(let text):
                        // Now and then Qwen3.5 ends a thought twice, and what it wrote in between stays.
                        if text == "</think>", message.content.last?.isNewline != false { break }
                        if message.content.isEmpty { Terminal.startLine() }
                        message.content += text
                        Terminal.show(text)
                        lastText = .now
                        lastThought = nil
                    case .toolCall(let call): reply.calls.append(call)
                    case .malformedCall(let text, let problem):
                        message.content += text
                        let advice = mayCallTools ? "Write the call again." : "Answer without tools now."
                        reply.problem = "\(problem) \(advice)"
                    case .finished(let reason, let usage, let writing):
                        isCut = reason == .length
                        reply.tokens = usage.completionTokens
                        reply.seconds = writing.seconds
                        size = isCut ? usage.promptTokens : usage.totalTokens
                    }
                } != nil
            }
        } catch let error as Failure {
            // The last message doesn't fit. If it stayed, nothing after it would fit either.
            size -= Self.size(of: messages.removeLast())
            throw error
        }
        Terminal.startLine()
        if Task.isCancelled {
            // Calls that won't be carried out have no place in the conversation.
            if !message.content.isEmpty { add(message) }
            throw CancellationError()
        }
        if isCut {
            reply.calls = []
            reply.problem = "The reply got too long, so it was cut and is lost. Write long texts in parts."
            return reply
        }
        if isCircling {
            let advice = mayCallTools ? "Take the next step now, or answer." : "Answer with what you know."
            reply.problem = "The reply only repeated itself, so it was cut and is lost. \(advice)"
            return reply
        }
        if isThinking, reply.calls.isEmpty, message.content.allSatisfy(\.isWhitespace) {
            // Now and then the whole answer is in the thought, where the user doesn't see it.
            return try await self.reply(isThinking: false, mayCallTools: mayCallTools)
        }
        if mayCallTools, reply.calls.isEmpty, reply.problem == nil,
            message.content.contains(#/\w:?\s*<parameter=\w+>|```\w*\s+run_shell_command\b/#)
        {
            // Now and then the 9B doesn't begin a call as it should. If that stayed, it would copy it.
            reply.problem = "The reply was a call that didn't begin like one, so it is lost. Call the tool."
            return reply
        }
        if !reply.calls.isEmpty { message.toolCalls = reply.calls }
        messages.append(message)
        reply.text = message.content
        return reply
    }

    /// Puts a summary in the place of the messages. `request` is what the user is waiting for, if anything.
    func compact(workingOn request: String? = nil) async throws {
        let last = messages[recentStart...]
        let old = messages.dropLast(last.count)
        // What a skill says holds until the work is done, and a summary would only name it.
        let skills = request == nil ? [] : skills(in: old)
        // The instructions, an earlier summary and the skills can't get any shorter.
        let others = old.count { $0.role != "system" } - skills.count
        guard others > (summaries.isEmpty ? 0 : 1) else { return }
        let task = summaries.isEmpty
            ? "Summarize our conversation, for somebody who goes on with the work from the summary alone."
            : "Bring the summary at the beginning of our conversation up to date, as one new summary. Where "
                + "the two differ, what is newer counts. Leave out what is settled and no longer matters."
        let question = """
            Our conversation got too long. \(task) Don't go on with the work and don't call tools. Use \
            exactly this format, without the sections that have nothing in them:

            \(Self.summaryFormat)

            Write short single lines, in all at most 500 words. Keep paths, names, commands, numbers and \
            errors exactly as they are. Leave out what another look at a file would show, and what isn't in \
            the conversation. Write nothing but the summary.
            """
        // As a message of the user, it has the model read again all it did for the last request. But as one
        // from a tool, the 35B now and then goes on with the work instead.
        let aside = Message(role: "tool", content: "The user stopped you here and says: \(question)")
        let plain = Message(role: "user", content: "\(question) A first try didn't have these headings.")
        var summary = ""
        for message in [request == nil ? Message(role: "user", content: question) : aside, plain]
        where !Self.isSummary(summary) {
            let text = try await ask(message, status: "shortening the conversation") {
                // Its thoughts would only be a first draft, and nothing comes after the summary.
                $0.reasoningBudget = 100
                $0.store = false
            }.content
            if Self.isSummary(text) || text.count > summary.count { summary = text }
        }
        if summary.isEmpty {
            throw CommandError("the conversation got too long and couldn't be shortened")
        }
        summary += reports(in: old)
        clear()
        summaries = [summary]
        let goal = request.map { request in
            """
            \n\nMy last request was: \(request.prefix(limit / 8))

            If you keep a list in a file, first bring it up to date with this. Then go on from there, \
            without doing again what is done. If nothing is left to do, answer my request in its language.
            """
        }
        let summed = "Our conversation so far, in short:\n\n\(past)\(goal ?? "")"
        add(Message(role: "user", content: summed, isFromLoom: true))
        (skills + last).forEach(add)
        Terminal.show([.folded("The conversation got long and was replaced by a summary", past)])
    }

    /// Where the last steps begin that stay word for word, as many as fit in a sixth of the memory, because
    /// the work goes on from them. When nearly nothing else is there, only the last step stays.
    private var recentStart: Int {
        let steps = messages.indices.filter { index in
            messages[index].isFromLoom != true && ["assistant", "user"].contains(messages[index].role)
        }
        var (start, size) = (messages.count, 0)
        for index in messages.indices.reversed() {
            size += Self.size(of: messages[index])
            if size > limit / 6 { break }
            if steps.contains(index) { start = index }
        }
        return start == steps.first ? steps.last ?? start : start
    }

    private static func isSummary(_ text: String) -> Bool {
        let headings = summaryFormat.split(separator: "\n").filter { $0.hasPrefix("## ") }
        return text.split(separator: "\n").contains { headings.contains($0) }
    }

    /// Whether what the skill says is still in there.
    func has(_ skill: Skill) -> Bool {
        messages.flatMap { $0.toolCalls ?? [] }.contains {
            $0.function.name == "skill" && $0.function.arguments.contains("\"\(skill.name)\"")
        }
    }

    /// Which files have what helpers answered, also before an earlier summary. The 35B left them out of its
    /// own, and then read all the code again by itself, over and over.
    private func reports(in messages: ArraySlice<Message>) -> String {
        let known = past.matches(of: #/\n- \/\S+\/answers\/\w+\.txt for .*/#).map { String($0.output) }
        let calls = messages.flatMap { $0.toolCalls ?? [] }.filter { $0.function.name == "for_each" }
        let files = calls.compactMap { call in
            messages.first { $0.toolCallId == call.id }?.content.firstMatch(of: #/\/\S+\/answers\/\w+\.txt/#)
                .map { "\n- \($0.output) for \(call.function.arguments.prefix(300))" }
        }
        if known.isEmpty, files.isEmpty { return "" }
        return "\n\nWhat helpers answered is in these files. Read those, and not again what they are about:"
            + (known + files).joined()
    }

    /// The calls of skills, each with what the skill says. The oldest give way when they are long.
    private func skills(in messages: ArraySlice<Message>) -> [Message] {
        let calls = messages.flatMap { $0.toolCalls ?? [] }.filter { $0.function.name == "skill" }
        var skills = calls.map { call in
            [Message(role: "assistant", content: "", toolCalls: [call])]
                + messages.filter { $0.toolCallId == call.id }
        }
        while Self.size(of: skills.joined()) > limit / 8 { skills.removeFirst() }
        return Array(skills.joined())
    }

    /// What is left of the user's request, as the model itself sees it, which it is then told to do. Nil when
    /// all is done.
    func whatIsLeft() async throws -> String? {
        let text = """
            The user asks before you stop: Is all of my request done? Compare it, part by part, with what \
            you really did and saw. What you skipped, only sampled or suppose counts as left. Don't call \
            tools now. If nothing is left, answer with only the word done. Otherwise write in at most 100 \
            words what is left and where to go on.
            """
        // As a message of the user, it would have the model read again all it did for the request.
        let question = Message(role: "tool", content: text, isFromLoom: true)
        let answer = try await ask(question, status: "checking that all is done")
        // Were they taken back, the model would have to read a part of the conversation again.
        [question, answer].forEach(add)
        // Now and then the model goes on after done and tells what it did.
        let isDone = answer.content.firstMatch(of: #/^\W*done\s*(?:[.!\n]|$)/#.ignoresCase()) != nil
        // Fewer words name nothing that is left, in any language.
        guard !isDone, answer.content.words.count > 3 else { return nil }
        add(Message(role: "tool", content: "Then do that now.", isFromLoom: true))
        return answer.content
    }

    /// What the model says to something in between, which leaves the conversation as it is.
    func answer(to question: String) async throws -> String {
        try await ask(Message(role: "tool", content: question), status: "answering").content
    }

    /// What the model says about the command that it has just called for, to the user who has to allow it.
    /// These are its own words, so the command itself has to be shown as well.
    func explanation() async throws -> String {
        let question = """
            [This has not run yet, because the user has to allow it first. Ask them for that now, in their \
            language and in one to three short sentences of everyday words, such as: I have written a script \
            that adds up the hours in your time sheets. It writes them into hours.csv. May I run it? Say \
            what it does and what it changes, and nothing about whether that can be taken back, as you are \
            often wrong about that. They see the command already, so write no code.]
            """
        return try await ask(Message(role: "tool", content: question), status: "explaining") {
            // They are waiting, and the model knows what it has just written.
            $0.reasoningBudget = 100
        }.content
    }

    /// What the user may write next, the likeliest first, as the model sees it. Empty when nothing is likely.
    /// It leaves the conversation as it is, and shows nothing while it is at work.
    func guesses() async throws -> [String] {
        // As a message of the user, it would have the model read again all it did for the request.
        let question = Message(role: "tool", content: Self.guessRequest)
        var prompt = request(for: messages + [question], isThinking: isThinking)
        prompt.toolChoice = "none"
        prompt.maxTokens = 200
        // This isn't worth a thought. But some models have to read everything again when that is switched
        // off, so it is only cut at once.
        prompt.reasoningBudget = 1
        var text = ""
        _ = try await generate(prompt) { if case .text(let new) = $0 { text += new } }
        try Task.checkCancellation()
        return Self.guesses(in: text)
    }

    /// At most three, without the marks of a list and the quotes that models put around them all the same. A
    /// longer line is no message, but the model going on with its work.
    private static func guesses(in text: String) -> [String] {
        let shape = #/
            \s* (?: (?: [\-*•›] | \d+[.\)] ) \s+ )?
            (?: ["„“«*]+ (?<quoted>.+?) ["”“»*]+ | (?<plain>.+?) ) \s*
            /#
        var seen: Set<String> = []
        let guesses = Worklist.answers(in: text)
            .compactMap { $0.wholeMatch(of: shape).flatMap { $0.quoted ?? $0.plain }.map(String.init) }
            .filter { guess in
                guess.count <= 80 && !guess.hasSuffix(":") && !guess.hasPrefix("<")
                    && seen.insert(guess.lowercased()).inserted
            }
        return Array(guesses.prefix(3))
    }

    /// Asks the model something, and leaves the conversation as it is.
    private func ask(
        _ question: Message, status: String, adjust: (inout Request) -> Void = { _ in }
    ) async throws -> Message {
        var answer = Message(role: "assistant", content: "", isFromLoom: true)
        // When it reasons, the model now and then goes on with the work instead. But some models have to
        // read everything again when that is switched off, so it isn't from the start.
        for isThinking in [isThinking, false] where answer.content.isEmpty {
            answer.reasoningContent = nil
            var prompt = request(for: messages + [question], isThinking: isThinking)
            prompt.toolChoice = "none"
            prompt.maxTokens = Self.answerLimit
            adjust(&prompt)
            try await Terminal.showing {
                "\(status), \(self.engine.status.withLock { $0.activity.description })"
            } during: {
                let start = try await generate(prompt) { event in
                    switch event {
                    case .text(let text): answer.content += text
                    case .reasoning(let text):
                        answer.reasoningContent = (answer.reasoningContent ?? "") + text
                    default: break
                    }
                }
                answer.content = start ?? answer.content
            }
            try Task.checkCancellation()
            answer.content = answer.content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return answer
    }

    /// Cuts the reply when it goes round in circles, and then returns what it had before that.
    private func generate(_ request: Request, handle: (ChatEvent) throws -> Void) async throws -> String? {
        // The engine is busy until then, and wouldn't notice that the user stops the work.
        await withTaskCancellationHandler {
            _ = await reading?.result
        } onCancel: { [reading] in
            reading?.cancel()
        }
        let request = try JSON.encode(request)
        let (events, continuation) = AsyncThrowingStream.makeStream(of: ChatEvent.self)
        async let generation: Void = {
            do {
                try await engine.generate(request) { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }()
        var (text, checked) = ("", 0)
        for try await event in events {
            try handle(event)
            guard case .text(let new) = event else { continue }
            text += new
            guard text.utf8.count > checked + 500 else { continue }
            checked = text.utf8.count
            // The engine stops as well, because `generation` is cancelled when this returns.
            if let start = Self.start(ofCircling: text) { return start }
        }
        await generation
        return nil
    }

    /// What `text` has before it goes round in circles, or nil if it doesn't. A model that wants to call a
    /// tool but may not writes again and again what it is about to do, the 35B once for 9 minutes.
    private static func start(ofCircling text: String) -> String? {
        var sentences: [(place: String.Index, words: String)] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, range, _, _ in
            let words = sentence?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !words.isEmpty { sentences.append((range.lowerBound, words)) }
        }
        let counts = Dictionary(sentences.map { ($0.words, 1) }, uniquingKeysWith: +)
        // Code that is shown before and after a change repeats itself too, but not so often. The last
        // sentence is mostly not whole yet.
        let circle = sentences.dropLast().reversed().prefix { counts[$0.words, default: 0] > 3 }
        guard circle.count >= 20, let place = circle.last?.place else { return nil }
        return String(text[..<place])
    }

    private func request(for messages: [Message], isThinking: Bool) -> Request {
        Request(
            messages: messages, tools: tools, reasoningEffort: isThinking ? effort.rawValue : "none",
            reasoningBudget: reasoningBudget ?? effort.budget, maxTokens: replyLimit, store: isStored)
    }

    /// What the model does while no text comes from it.
    private func status(since lastText: ContinuousClock.Instant) -> String? {
        let activity = engine.status.withLock { $0.activity }
        switch activity {
        case .asleep, .idle: return nil
        case .loading, .reading: return activity.description
        // After this long without text the model is writing a call.
        case .writing: return ContinuousClock.now - lastText > .seconds(1) ? activity.description : nil
        }
    }
}
