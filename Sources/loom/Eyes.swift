import CoreImage
import CryptoKit
import Foundation
import MLX
import MLXLMCommon
import MLXVLM

/// Prepares pictures for a model that can see.
///
/// Among loom's tokens a picture is a negative number of its own, repeated for each token it takes. So two
/// conversations with different pictures differ for the cache as they would with different words.
final class Eyes {
    /// Tokens for one picture at most. The vision part compares each spot with all others, so with more it
    /// soon gets slow.
    static let tokenLimit = 1280
    /// A token stands for a square with sides of this many pixels.
    static let tokenSide = 32
    /// What the chat templates of Qwen write in the place of a picture.
    static let mark = "<|image_pad|>"

    /// The token of `mark`.
    let markToken: Int
    private let processor: Qwen3VLProcessor
    /// The pictures in the requests at work.
    private var pictures: [Int: Data] = [:]
    /// The sizes of all pictures so far, as many squares high and wide as tokens.
    private var sizes: [Int: (height: Int, width: Int)] = [:]

    /// Nil for a model that only reads text.
    init?(of context: ModelContext) {
        guard let processor = context.processor as? Qwen3VLProcessor,
            let markToken = context.tokenizer.convertTokenToId(Self.mark)
        else { return nil }
        self.processor = processor
        self.markToken = markToken
    }

    /// Puts `pictures` in the places that the chat template marked for them.
    func place(_ pictures: [Data], in tokens: [Int]) throws -> [Int] {
        var rest = pictures[...]
        let placed = try tokens.flatMap { token in
            guard token == markToken, let picture = rest.popFirst() else { return [token] }
            return try self.tokens(for: picture)
        }
        guard rest.isEmpty else {
            throw Failure(status: 400, message: "The model's chat template left out a picture.")
        }
        return placed
    }

    /// Lets go of the pictures, for when no request is at work.
    func forget() { pictures = [:] }

    private func tokens(for picture: Data) throws -> [Int] {
        let id = -1 - SHA256.hash(data: picture).prefix(7).reduce(0) { $0 << 8 | Int($1) }
        pictures[id] = picture
        if sizes[id] == nil {
            let frame = try prepare(picture).1
            sizes[id] = (frame.h / 2, frame.w / 2)
        }
        let size = sizes[id]!
        return Array(repeating: id, count: size.height * size.width)
    }

    /// The picture behind a negative token.
    func picture(_ id: Int) throws -> LMInput.ProcessedImage {
        let (pixels, frame) = try prepare(pictures[id]!)
        return LMInput.ProcessedImage(pixels: pixels, frames: [frame])
    }

    /// What to add to the number of `tokens` for the position of the next one. A picture moves the text
    /// after it on by its longer side only.
    func shift(after tokens: ArraySlice<Int>) -> Int {
        var shift = 0
        var last = 0
        for token in tokens where token != last {
            if let size = sizes[token] { shift += max(size.height, size.width) - size.height * size.width }
            last = token
        }
        return shift
    }

    private func prepare(_ picture: Data) throws -> (MLXArray, THW) {
        guard let image = CIImage(data: picture, options: [.applyOrientationProperty: true]) else {
            throw Failure(status: 400, message: "A picture in the request can't be read.")
        }
        do {
            let limit = Self.tokenLimit * Self.tokenSide * Self.tokenSide
            return try processor.preprocess(images: [image], processing: .init(maxPixels: limit))
        } catch {
            throw Failure(status: 400, message: "A picture can't be used: \(describe(error))")
        }
    }
}

extension LMOutput.State {
    /// `shift` is what `Eyes` say, nil for a model without them. The MTP layer needs the model's own state
    /// after each token.
    init(shift: Int?, forMTP: Bool = false) {
        self.init()
        // Qwen3.5 asks for this. Qwen4 finds it out by itself.
        if let shift { self[LMOutput.Key<MLXArray>("qwen35.ropeDeltas")] = MLXArray([Int32(shift)]) }
        if forMTP { self[mtpEmitFlagKey] = true }
    }
}

extension LanguageModel {
    /// Reads a picture. `tokens` hold its place.
    func read(
        _ picture: LMInput.ProcessedImage, as tokens: MLXArray, into layers: [any KVCache],
        state: LMOutput.State
    ) throws -> LMOutput.State? {
        let input = LMInput(text: LMInput.Text(tokens: tokens), image: picture)
        do {
            guard case .logits(let output) = try prepare(
                input, cache: layers, state: state, prefill: PrefillParameters())
            else { return nil }
            return output.state
        } catch let error where !(error is CancellationError) {
            throw Failure(status: 500, message: "The model can't look at the picture: \(describe(error))")
        }
    }
}
