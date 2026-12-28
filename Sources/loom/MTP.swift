import Foundation
import MLX
import MLXLMCommon

/// The small layer some models come with to guess the tokens ahead (multi-token prediction). The model
/// checks several guesses in little more time than it takes to write one token.
final class MTP {
    /// The most common tokens come first in the vocabulary. The rest would make a guess take half as long
    /// again, for tokens that are rarely guessed right.
    private static let guessable = 131_072

    fileprivate let layer: any StatefulMTPDrafterModel
    fileprivate let model: any LanguageModel
    /// The model's output layer, cut to the tokens worth guessing.
    fileprivate let head: (weight: MLXArray, scales: MLXArray, biases: MLXArray)?

    init(_ part: any MTPDrafterModel, for model: any LanguageModel) throws {
        guard let layer = part as? any StatefulMTPDrafterModel else {
            throw CommandError("loom can't use an MTP layer of type \(type(of: part))")
        }
        try layer.validateCompatibility(with: model)
        self.layer = layer
        self.model = model
        let weights = model.parameters().flattened()
        func rows(_ name: String) -> MLXArray? {
            weights.first { $0.0.hasSuffix("lm_head.\(name)") }?.1[..<Self.guessable]
        }
        if let weight = rows("weight"), let scales = rows("scales"), let biases = rows("biases") {
            head = (weight, scales, biases)
        } else {
            // Not quantized, or shared with the embeddings: the layer then guesses over all tokens.
            head = nil
        }
    }

    /// Where `loom pull` finds the layer that belongs to `model`. Hugging Face ignores case in names.
    static func repository(for model: String) -> String? {
        ["Qwen3.5-4B", "Qwen3.5-9B", "Qwen3.6-27B", "Qwen3.6-35B-A3B", "Qwen3.8-27B"]
            .first { model.lowercased().hasPrefix("\($0.lowercased())-") }
            .map { "mlx-community/\($0)-MTP-4bit" }
    }

    /// Runs the model and also returns its state after each token, which the layer builds on.
    fileprivate func run(
        _ tokens: MLXArray, _ layers: [any KVCache], shift: Int?
    ) -> (logits: MLXArray, states: MLXArray) {
        let output = model(
            LMInput.Text(tokens: tokens), cache: layers, state: .init(shift: shift, forMTP: true))
        // Every model that passed `validateCompatibility` answers the flag with its states.
        return (output.logits, output.state![mtpLastHiddenStatesKey]!)
    }
}

/// What the MTP layer has read of one conversation. It takes each token together with the model's state
/// just before it, so for `n` tokens read by the model it has read `n - 1`, not counting its own guesses.
final class MTPHistory {
    fileprivate let mtp: MTP
    private var state: MTPDrafterState
    private let sampler = GuessSampler()
    /// The model's state after the last token it has read.
    fileprivate(set) var last: MLXArray?

    convenience init(_ mtp: MTP) {
        self.init(mtp, state: mtp.layer.makeState(parameters: nil), last: nil)
    }

    private init(_ mtp: MTP, state: MTPDrafterState, last: MLXArray?) {
        self.mtp = mtp
        self.state = state
        self.last = last
    }

    /// The history of a conversation that shares the first `length` tokens. `last` is the model's state
    /// after them.
    func branch(at length: Int, last: MLXArray?) -> MTPHistory {
        let layers = state.cache.map { $0.cut(by: $0.length - (length - 1)) }
        return MTPHistory(mtp, state: MTPDrafterState(cache: layers, nextPosition: length - 1), last: last)
    }

    /// Bytes that it takes in memory.
    var size: Int { state.cache.reduce(0) { $0 + $1.size } }

    /// What it has to remember of the first `count` tokens, as caches, which the library can save.
    func parts(at count: Int) -> [any KVCache] {
        rewind(to: count - 1)
        return state.cache + [ArraysCache(last)]
    }

    /// The history of a conversation of `count` tokens, out of the parts that were saved of it.
    func restored(at count: Int, from next: () throws -> any KVCache) throws -> MTPHistory {
        let layers = try state.cache.map { _ in try next() }
        let last = (try next() as? ArraysCache)?[0]
        return MTPHistory(mtp, state: MTPDrafterState(cache: layers, nextPosition: count - 1), last: last)
    }

    /// Lets the model read `tokens`, and this layer with it. `count` tokens were read before.
    func read(_ tokens: MLXArray, after count: Int, into layers: [any KVCache], shift: Int?) {
        read(tokens, after: count, states: mtp.run(tokens, layers, shift: shift).states)
    }

    /// The same for a picture. `tokens` hold its place.
    func read(
        _ picture: LMInput.ProcessedImage, as tokens: MLXArray, after count: Int,
        into layers: [any KVCache], shift: Int?
    ) throws {
        let state = try mtp.model.read(
            picture, as: tokens, into: layers, state: .init(shift: shift, forMTP: true))
        // Qwen4 doesn't tell its states in a picture. With the one before it in their place the next guesses
        // may be worse, but wrong ones only take time. Text always comes first, so there is one.
        let states = state?[mtpLastHiddenStatesKey] ?? repeated(last!, count: tokens.dim(1), axis: 1)
        read(tokens, after: count, states: states)
    }

    private func read(_ input: MLXArray, after count: Int, states: MLXArray) {
        let end = input.dim(1) - 1
        rewind(to: count - 1)
        // In a conversation that was cut somewhere, the state before the first token isn't known. The one
        // after it has to do. A guess may then be wrong, which only takes time.
        if let last = last ?? (count > 0 ? states[0..., ..<1, 0...] : nil) {
            follow(input, after: concatenated([last, states[0..., ..<end, 0...]], axis: 1))
        } else if end > 0 {
            follow(input[0..., 1...], after: states[0..., ..<end, 0...])
        }
        // Nothing asks for a guess here, and an unused one would hold on to the states of this pass.
        state.seedToken = nil
        sampler.chance = nil
        state.seedHidden = nil
        let final = Self.lastState(of: states)
        eval(final, state.cache)
        last = final
    }

    /// Forgets the guesses that follow the first `count` tokens.
    fileprivate func rewind(to count: Int) {
        state.nextPosition = max(count, 0)
        for layer in state.cache { layer.trim(layer.length - state.nextPosition) }
    }

    /// Reads `tokens`. `states` starts with the model's state before each of them.
    fileprivate func follow(_ tokens: MLXArray, after states: MLXArray) {
        let end = tokens.dim(1) - 1
        mtp.layer.commitDrafterState(
            target: mtp.model, targetHidden: states, draftTokens: tokens, acceptedCount: end,
            finalToken: tokens[0..., end...], positionDeltas: nil, state: &state, sampler: sampler)
    }

    /// A copy, because a slice would keep all the states in memory.
    fileprivate static func lastState(of states: MLXArray) -> MLXArray {
        states.take(MLXArray([states.dim(1) - 1]), axis: 1)
    }

    /// Up to `count` tokens the layer expects next. Each guess builds on the one before.
    fileprivate func guess(_ count: Int) -> [MLXArray] {
        var guesses: [MLXArray] = []
        while guesses.count < count, let token = state.seedToken {
            guard let hidden = state.seedHidden else {
                // The layer of Qwen4 leaves nothing to build a second guess on. With one guess in a pass,
                // the wrong ones cost more than the right ones save, unless most are right.
                if let chance = sampler.chance, chance.item(Float.self) > 0.5 { guesses.append(token) }
                break
            }
            guesses.append(mtp.head.map { guess(from: hidden, with: $0) } ?? token)
            if guesses.count < count { follow(guesses[guesses.count - 1], after: hidden) }
        }
        // The GPU starts on them while the reply so far is sent. Without guesses it still has to update
        // the cache, or that work would pile up.
        asyncEval(guesses, state.cache)
        return guesses
    }

    private func guess(
        from hidden: MLXArray, with head: (weight: MLXArray, scales: MLXArray, biases: MLXArray)
    ) -> MLXArray {
        let width = hidden.dim(-1)
        let logits = quantizedMM(
            hidden, head.weight, scales: head.scales, biases: head.biases,
            groupSize: width / head.scales.dim(-1), bits: 32 * head.weight.dim(-1) / width)
        return argMax(logits, axis: -1).asType(.int32)
    }
}

/// Takes the likeliest token, and keeps the chance the layer gives it.
private final class GuessSampler: LogitSampler {
    var chance: MLXArray?

    func sample(logits: MLXArray) -> MLXArray {
        chance = softmax(logits, axis: -1).max(axis: -1)
        return argMax(logits, axis: -1)
    }
}

/// Writes a reply with the help of the MTP layer: the same tokens the model would choose without it, but
/// up to eight in one pass.
struct MTPIterator: IteratorProtocol {
    /// MLX reads this many tokens in almost the time of one, at least on an M3 Pro.
    private static let passLimit = 8

    private let history: MTPHistory
    private let conversation: CachedPrompt
    private let sampler: any LogitSampler
    private var processor: (any LogitProcessor)?
    private let ban: SuppressTokensProcessor?
    private let stopTokens: Set<Int>
    private let shift: Int?
    private var remaining: Int
    /// Tokens that are certain, but not yet read by the model.
    private var pending: [Int]
    private var guesses: [MLXArray] = []
    private var written: ArraySlice<Int> = []
    private var passes = 0

    /// The model must have read all of `prompt` except its last token.
    init(
        _ history: MTPHistory, conversation: CachedPrompt, prompt: [Int], parameters: GenerateParameters,
        limit: Int, stopTokens: Set<Int>, forbidden: Int?, shift: Int?
    ) {
        self.history = history
        self.conversation = conversation
        self.stopTokens = stopTokens
        self.shift = shift
        sampler = parameters.sampler()
        // Not shown the prompt: penalties are for what the reply repeats.
        processor = parameters.processor()
        ban = forbidden.flatMap { SuppressTokensProcessor(tokenIds: [$0]) }
        remaining = limit
        pending = Array(prompt[conversation.tokens.count...])
        history.rewind(to: conversation.tokens.count - 1)
        if let last = history.last {
            history.follow(MLXArray(pending, [1, pending.count]), after: last)
        }
        guess(2)
    }

    /// Whether all that the model has read or chosen so far was also returned.
    var isBetweenPasses: Bool { written.isEmpty }

    mutating func next() -> Int? {
        guard remaining > 0 else { return nil }
        remaining -= 1
        if written.isEmpty { written = autoreleasepool { pass() } }
        return written.removeFirst()
    }

    /// Reads the pending tokens and the guesses, and returns the right guesses and the token after them.
    private mutating func pass() -> ArraySlice<Int> {
        let layers = conversation.layers
        let known = pending.count
        let undo = layers.map { $0.canBeCut ? nil : $0.state }
        let (logits, states) = history.mtp.run(
            concatenated([MLXArray(pending, [1, known])] + guesses, axis: 1), layers, shift: shift)
        var choices = logits[0, (known - 1)..., 0...]
        choices = processor?.process(logits: choices) ?? choices
        choices = ban?.process(logits: choices) ?? choices
        let drawn = sampler.sample(logits: choices)
        processor?.didSample(token: drawn)
        eval([drawn, states] + guesses + layers.flatMap { $0.innerState() })

        let tokens = drawn.asArray(Int.self)
        // The next prompt won't have what follows a stop token, so that counts as a wrong guess.
        let right = zip(tokens, guesses.map { $0.item(Int.self) })
            .prefix { $0 == $1 && !stopTokens.contains($0) }.count
        let new = tokens[...right]
        history.rewind(to: conversation.tokens.count - 1 + known)
        history.follow(MLXArray(Array(new), [1, new.count]), after: states[0..., (known - 1)..., 0...])
        if right == guesses.count {
            conversation.tokens += pending + new.dropLast()
            history.last = MTPHistory.lastState(of: states)
            pending = [tokens[right]]
        } else {
            // Recurrent layers can't drop the wrong guesses. All layers go back to where they were, and
            // read the right ones again in the next pass.
            for (layer, state) in zip(layers, undo) {
                if let state {
                    var layer = layer
                    layer.state = state
                } else {
                    layer.trim(known + guesses.count)
                }
            }
            pending += new
        }
        // Guess further where it goes well, as in code that repeats, and less where it doesn't.
        guess(right + 1)

        passes += 1
        // The conversation outgrows its buffers now and then, and MLX would keep the old ones.
        if passes % 128 == 0 { Memory.clearCache() }
        return new
    }

    private mutating func guess(_ count: Int) {
        // Penalties depend on the token before, so with them the model takes one token at a time.
        // Pending tokens that fill a pass go without a guess: a wrong one would have all of them read
        // again, and in text that can't be guessed they would only pile up.
        guesses = history.guess(processor == nil ? min(count, Self.passLimit - pending.count) : 0)
    }
}
