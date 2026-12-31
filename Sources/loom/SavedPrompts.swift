import Foundation
import MLX
import MLXLMCommon

/// Conversations that a model has read, kept in ~/loom/cache for after loom was closed. Loading a long one
/// takes a moment, and reading it again would take minutes. They are encrypted, because the text of a
/// conversation can be told from them. Each layer goes to disk and comes back on its own, so that hardly any
/// more memory is needed for that.
struct SavedPrompts {
    /// Comes first in a file, so that the layers can stay where they are until they are needed.
    private struct Head: Codable {
        let version: String
        let outline: CachedPrompt.Outline
    }

    private static let root = Loom.folder.appending(path: "cache/conversations")
    /// Fewer tokens are read again in two or three seconds, and some layers need as much room for them as for
    /// many. The instructions of `loom agent` have more, about 3500.
    private static let minimum = 1024
    /// This build of loom. Another one may keep conversations in another way.
    private static let program = Bundle.main.executableURL.flatMap { try? stamp(of: $0) } ?? ""

    /// Bytes for the conversations of all models together.
    private let limit: Int
    private let folder: URL
    /// What one model has read means nothing to another, nor to the same one once its files have changed.
    private let version: String
    /// By the names of their files.
    private var outlines: [String: CachedPrompt.Outline] = [:]

    init(for model: URL, limit: Int) throws {
        self.limit = limit
        folder = Self.root.appending(path: model.lastPathComponent)
        version = try Self.program + Self.stamps(of: model)
        try Self.shrink(to: limit)
        if limit == 0 { return }
        // Without the key they would all seem to be damaged, and new ones could never be read.
        _ = try Vault.lasting.get()
        guard folder.exists else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let file = folder.appending(path: name)
            var pieces = try? Vault.Reader(file, as: .prompts)
            let head = try? pieces?.next().map { try JSONDecoder().decode(Head.self, from: $0) }
            if let head, head.version == version {
                outlines[name] = head.outline
            } else {
                // Of another version, or damaged.
                try Self.delete(file)
            }
        }
    }

    /// The one that shares the longest beginning with `tokens`, and how long that is, if more than `length`.
    mutating func prompt(
        for tokens: [Int], beyond length: Int, orNew new: () throws -> CachedPrompt
    ) throws -> (CachedPrompt, Int)? {
        // Of those that share as much, the shortest loads fastest.
        let best = outlines.map { ($0.key, $0.value, length: $0.value.reusableLength(for: tokens)) }
            .max { ($0.length, -$0.1.tokens.count) < ($1.length, -$1.1.tokens.count) }
        guard let (name, outline, longer) = best, longer > length else { return nil }
        // Comes first, because Qwen4 tells the library about its kind of cache when it makes one.
        let empty = try new()
        let file = folder.appending(path: name)
        do {
            let prompt = try CachedPrompt(outline, parts: Self.parts(in: file, like: empty), like: empty)
            prompt.file = file
            // Others are deleted before it. If that fails, it is only deleted sooner.
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
            return (prompt, longer)
        } catch {
            // Damaged, or gone: the user may delete it at any time. The model reads the conversation again.
            outlines[name] = nil
            try? Self.delete(file)
            return nil
        }
    }

    func reply(withCall id: String) -> CachedPrompt.Reply? {
        outlines.values.lazy.compactMap { $0.replies[id] }.first
    }

    /// Writes `prompts`, the one used last at the end, in place of older ones. The model should be done with
    /// them, because it can't return to as many points in them afterwards.
    mutating func save(_ prompts: [CachedPrompt]) throws {
        var room = limit
        var new: [(prompt: CachedPrompt, parts: [any KVCache])] = []
        for prompt in prompts.reversed() where prompt.hasMessages && prompt.tokens.count >= Self.minimum {
            let old = prompt.file
            if let old, !prompt.isKept { try drop(old) }
            // Nothing was added to it since then. But another one may have needed its place on disk.
            let isSaved = old.map {
                outlines[$0.lastPathComponent]?.tokens == prompt.tokens && $0.exists
            } ?? false
            guard prompt.isKept, !isSaved else { continue }
            prompt.dropCheckpoints(below: Self.minimum)
            let parts = prompt.parts
            let size = parts.flatMap(\.state).reduce(0) { $0 + $1.nbytes }
            guard size <= room else { continue }
            room -= size
            new.append((prompt, parts))
            if let old { try drop(old) }
        }
        try Self.shrink(to: room)
        guard !new.isEmpty else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (prompt, parts) in new.reversed() {
            let name = "\(UUID().uuidString).loom"
            let file = folder.appending(path: name)
            do {
                let writer = try Vault.Writer(file, as: .prompts)
                try writer.write(JSONEncoder().encode(Head(version: version, outline: prompt.outline)))
                for part in parts { try autoreleasepool { try writer.write(Self.data(of: part)) } }
            } catch {
                // Such as on a full disk, where what is there of it would only take room.
                try Self.delete(file)
                throw error
            }
            (outlines[name], prompt.file) = (prompt.outline, file)
            // Of the copies that were written.
            Memory.clearCache()
        }
    }

    private mutating func drop(_ file: URL) throws {
        outlines[file.lastPathComponent] = nil
        try Self.delete(file)
    }

    // MARK: - Layers

    /// What the library calls the kind of a layer, among the values that it needs to make one again.
    private static let kind = "kind"

    private static func data(of part: any KVCache) throws -> Data {
        let arrays = Dictionary(uniqueKeysWithValues: part.state.enumerated().map { ("\($0)", $1) })
        var values = Dictionary(uniqueKeysWithValues: part.metaState.enumerated().map { ("\($0)", $1) })
        values[kind] = type(of: part).serializedClassName
        return try saveToData(arrays: arrays, metadata: values)
    }

    /// All that was saved of a conversation. `new` is an empty one for the same model.
    private static func parts(in file: URL, like new: CachedPrompt) throws -> [any KVCache] {
        let kinds = Dictionary(
            (new.parts + [ArraysCache(nil)]).map { (type(of: $0).serializedClassName, type(of: $0)) }
        ) { first, _ in first }
        guard var pieces = try Vault.Reader(file, as: .prompts), try pieces.next() != nil else {
            throw Vault.Problem.damaged
        }
        var parts: [any KVCache] = []
        func next() throws -> (any KVCache)? {
            guard let piece = try pieces.next() else { return nil }
            let (arrays, values) = try loadArraysAndMetadata(data: piece)
            // Only now they are read, and the piece can go.
            try withError { eval(arrays.values) }
            guard let kind = kinds[values[kind]] else { throw Vault.Problem.damaged }
            return try kind.restore(
                state: (0..<arrays.count).compactMap { arrays["\($0)"] },
                metaState: (0..<values.count - 1).compactMap { values["\($0)"] })
        }
        while let part = try autoreleasepool(invoking: next) { parts.append(part) }
        return parts
    }

    // MARK: - Files

    /// Deletes the conversations used longest ago, of any model, until the others take no more than `room`.
    /// Those that older looms haven't encrypted go in any case, as this one couldn't use them.
    private static func shrink(to room: Int) throws {
        guard root.exists else { return }
        var files: [(file: URL, size: Int, date: Date)] = []
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
            let file = root.appending(path: path)
            if path.contains(".safetensors") { try delete(file) }
            guard path.hasSuffix(".loom") else { continue }
            // One that is gone meanwhile takes no room.
            guard
                let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                let size = values.fileSize, let date = values.contentModificationDate
            else { continue }
            files.append((file, size, date))
        }
        var total = 0
        for (file, size, _) in files.sorted(by: { $0.date > $1.date }) {
            total += size
            if total > room { try delete(file) }
        }
    }

    private static func delete(_ file: URL) throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {
            // The user or another loom was faster.
        }
    }

    private static func stamps(of model: URL) throws -> String {
        let model = model.resolvingSymlinksInPath()
        return try FileManager.default.subpathsOfDirectory(atPath: model.path).sorted()
            .filter { ["json", "safetensors"].contains(($0 as NSString).pathExtension) }
            .map { "\n\($0) \(try stamp(of: model.appending(path: $0)))" }.joined()
    }

    /// Differs once the file has changed.
    private static func stamp(of file: URL) throws -> String {
        let file = file.resolvingSymlinksInPath()
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(values.fileSize ?? 0) \(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }
}
