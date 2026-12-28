import Foundation
import MLX
import MLXLMCommon

/// Conversations the model has already read, so that a request only pays for what is new in it.
struct PromptCache {
    /// So many stay that nothing goes to disk of, such as those of helpers. Several looms may have one.
    private static let looseLimit = 3

    /// Nil when the disk can't be used.
    private var saved: SavedPrompts?
    /// Bytes that they may take in memory. The first number is what they take now.
    private let share: (Int) -> Int
    /// Least recently used first.
    private var prompts: [CachedPrompt] = []

    init(saved: SavedPrompts?, share: @escaping (Int) -> Int) {
        self.saved = saved
        self.share = share
    }

    /// Returns the longest cached beginning of `tokens`, ready to be continued.
    mutating func prompt(
        for tokens: [Int], orNew new: () throws -> CachedPrompt
    ) throws -> CachedPrompt {
        let lengths = prompts.map { $0.outline.reusableLength(for: tokens) }
        let best = lengths.indices.max { lengths[$0] < lengths[$1] }
        var (source, length) = (best.map { prompts[$0] }, best.map { lengths[$0] } ?? 0)
        if let (loaded, longer) = try saved?.prompt(for: tokens, beyond: length, orNew: new) {
            (source, length) = (loaded, longer)
        }
        let prompt: CachedPrompt
        if let source, length > 0 {
            // Cut before its last question, the source is a different conversation worth keeping. And what
            // another request works on is that one's own.
            if length >= source.questionEnd, !source.isInUse { prompts.removeAll { $0 === source } }
            prompt =
                length == source.tokens.count && !source.isInUse ? source : source.branch(at: length)
        } else {
            prompt = try new()
        }
        prompts.append(prompt)
        makeRoom()
        return prompt
    }

    /// Lets go of those used longest ago, except for the last one, which is about to be used. What more will
    /// come after goes to disk, from where it is back in a moment.
    private mutating func makeRoom() {
        let loose = prompts.dropLast().filter { !$0.isKept && !$0.isInUse }
        for prompt in loose.dropLast(Self.looseLimit - 1) { prompts.removeAll { $0 === prompt } }
        while true {
            let size = prompts.reduce(0) { $0 + $1.size }
            let others = prompts.dropLast().filter { !$0.isInUse }
            guard size > share(size), let prompt = others.first(where: { !$0.isKept }) ?? others.first
            else { return }
            prompts.removeAll { $0 === prompt }
            // If this fails, the model only has to read it again.
            if prompt.isKept { try? saved?.save([prompt]) }
        }
    }

    func reply(withCall id: String) -> CachedPrompt.Reply? {
        prompts.lazy.compactMap { $0.replies[id] }.first ?? saved?.reply(withCall: id)
    }

    /// Drops those in memory, but not what is on disk.
    mutating func forget() {
        prompts = []
    }

    /// Writes to disk the one that `tokens` go on with, or all, for when the model isn't in memory any more.
    mutating func save(_ tokens: [Int]?) throws {
        let chosen = tokens.map { best(for: $0).map { [$0] } ?? [] } ?? prompts
        try saved?.save(chosen.filter { !$0.isInUse })
    }

    /// Whether a request is at work on the one that `tokens` go on with.
    func isInUse(_ tokens: [Int]) -> Bool { best(for: tokens)?.isInUse == true }

    private func best(for tokens: [Int]) -> CachedPrompt? {
        let lengths = prompts.map { $0.outline.reusableLength(for: tokens) }
        return lengths.indices.max { lengths[$0] < lengths[$1] }.map { prompts[$0] }
    }
}

/// One conversation: the tokens the model has read and the state they left in each layer.
final class CachedPrompt {
    /// An assistant turn that called tools, exactly as the model wrote it.
    struct Reply: Codable {
        let thought: String
        let text: String
        let calls: [ToolCall.Function]
    }

    /// What tells how much of a conversation is of use for a prompt.
    struct Outline: Codable {
        let tokens: [Int]
        let questionEnd: Int
        /// The lengths that it can be cut to.
        let checkpoints: [Int]
        /// Whether it can be cut anywhere.
        let canBeCut: Bool
        let replies: [String: Reply]

        func reusableLength(for prompt: [Int]) -> Int {
            // The model has to read at least one token to predict the next.
            let limit = min(tokens.count, prompt.count - 1)
            var length = 0
            while length < limit, tokens[length] == prompt[length] { length += 1 }
            if length == tokens.count || canBeCut { return length }
            return checkpoints.last { $0 <= length } ?? 0
        }
    }

    /// A copy of the layers that cannot be cut back to an earlier token, about 50 MB in Qwen3.5-9B.
    private struct Checkpoint {
        let length: Int
        let layers: [(any KVCache)?]
        /// The model's state at that point, for the MTP layer.
        let state: MLXArray?
    }

    /// Always in step with what `layers` have read.
    var tokens: [Int] = []
    let layers: [any KVCache]
    /// Only for models that have an MTP layer.
    let history: MTPHistory?
    /// Keyed by the id of the first tool call.
    var replies: [String: Reply] = [:]
    /// Where new conversations may part from it: after the first instructions, and after all of them.
    var starts: [Int] = []
    /// Right after the last thing the user wrote. The next prompt of the conversation may part from it there.
    var questionEnd = 0
    private var checkpoints: [Checkpoint] = []
    /// Where it is on disk, as far as it had come by then.
    var file: URL?
    /// Whether it is to be saved.
    var isKept = true
    /// Whether a request is at work on it, and nothing else may change it.
    var isInUse = false

    init(layers: [any KVCache], history: MTPHistory?) {
        self.layers = layers
        self.history = history
    }

    var outline: Outline {
        Outline(
            tokens: tokens, questionEnd: questionEnd, checkpoints: checkpoints.map(\.length),
            canBeCut: layers.allSatisfy(\.canBeCut), replies: replies)
    }

    /// Bytes that it takes in memory.
    var size: Int {
        let caches = layers + checkpoints.flatMap { $0.layers.compactMap(\.self) }
        return caches.reduce(history?.size ?? 0) { $0 + $1.size }
    }

    /// Remembers this point as one a later prompt can return to.
    func saveCheckpoint(isQuestionEnd: Bool = false) {
        if isQuestionEnd { questionEnd = tokens.count }
        checkpoints.append(
            Checkpoint(
                length: tokens.count, layers: layers.map { $0.canBeCut ? nil : $0.copy() },
                state: history?.last))
        // Keep the starts, the end and the last question, where the next prompt parts from this one if the
        // model reasons. Of the others only one stays: drop the one that leaves the smallest gap.
        func gap(_ index: Int) -> Int {
            checkpoints[index + 1].length - (index > 0 ? checkpoints[index - 1].length : 0)
        }
        let others = checkpoints.indices.dropLast().filter {
            !(starts + [questionEnd]).contains(checkpoints[$0].length)
        }
        guard others.count > 1, let crowded = others.min(by: { gap($0) < gap($1) }) else { return }
        checkpoints.remove(at: crowded)
    }

    /// A separate conversation that shares the first `length` tokens, a length `reusableLength` returned.
    func branch(at length: Int) -> CachedPrompt {
        let checkpoint = checkpoints.last { $0.length == length }
        let branch = CachedPrompt(
            layers: layers.indices.map { index in
                checkpoint?.layers[index]?.copy() ?? layers[index].cut(by: tokens.count - length)
            },
            history: history?.branch(
                at: length, last: length == tokens.count ? history?.last : checkpoint?.state))
        branch.tokens = Array(tokens[..<length])
        branch.checkpoints = checkpoints.filter { $0.length <= length }
        branch.replies = replies
        if length >= questionEnd {
            // It takes the place of this one.
            branch.questionEnd = questionEnd
            branch.file = file
        }
        return branch
    }

    // MARK: - On disk

    /// Whether anything follows the instructions. Those alone aren't worth a file.
    var hasMessages: Bool { tokens.count > starts.last ?? .max }

    /// All that it remembers, as a list of caches, which the library can save.
    var parts: [any KVCache] {
        layers + (history?.parts(at: tokens.count) ?? [])
            + checkpoints.flatMap { $0.layers.compactMap { $0 } + [ArraysCache($0.state)] }
    }

    /// A conversation out of what was saved of it. `new` is an empty one for the same model.
    init(_ outline: Outline, parts: [any KVCache], like new: CachedPrompt) throws {
        var rest = parts.makeIterator()
        func next() throws -> any KVCache {
            guard let part = rest.next() else { throw CommandError("a part is missing") }
            return part
        }
        layers = try new.layers.map { _ in try next() }
        history = try new.history?.restored(at: outline.tokens.count, from: next)
        checkpoints = try outline.checkpoints.map { length in
            Checkpoint(
                length: length, layers: try new.layers.map { $0.canBeCut ? nil : try next() },
                state: (try next() as? ArraysCache)?[0])
        }
        tokens = outline.tokens
        questionEnd = outline.questionEnd
        replies = outline.replies
    }

    /// Drops the checkpoints that aren't worth their place on disk. The others are where a new conversation
    /// or the next prompt of this one may part from it, unless less than `minimum` tokens lie before them.
    func dropCheckpoints(below minimum: Int) {
        let far = starts.filter { $0 - starts[0] >= minimum }
        let needed = starts.prefix(1) + far + [questionEnd]
        checkpoints.removeAll { $0.length < minimum || !needed.contains($0.length) }
    }
}

extension ArraysCache {
    /// A single array among caches.
    convenience init(_ array: MLXArray?) {
        self.init(size: 1)
        self[0] = array
    }
}

extension KVCache {
    /// Plain attention keeps every token apart, so its state at an earlier token is a slice of the
    /// current one. Recurrent and sliding-window layers overwrite theirs, sooner or later.
    var canBeCut: Bool { isTrimmable(after: .max) }

    /// The tokens it has read. A list of caches doesn't count them itself.
    var length: Int { (self as? CacheList)?[0].offset ?? offset }

    /// Bytes that it takes in memory.
    var size: Int { state.reduce(0) { $0 + $1.nbytes } }

    /// A copy that hasn't read the last `count` tokens.
    func cut(by count: Int) -> any KVCache {
        let cut = copy()
        cut.trim(count)
        // The first copy still takes the memory of what was cut.
        return cut.copy()
    }
}
