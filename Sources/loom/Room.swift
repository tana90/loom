import Foundation
import MLX

/// Whether the Mac has enough memory left for a model. Without it macOS moves the memory of everything that
/// runs to disk and back, and the whole Mac hardly answers any more.
enum Room {
    /// For conversations and calculations. In 8 hours of work the 35B took up to 4 GB more than its weights,
    /// with 65,536 tokens of context. A smaller one saves little, a larger one takes more.
    private static func reserve(for context: Int) -> Int { max(context * 61_000, 4_000_000_000) }
    /// How much Metal advises a program to use at once, about three quarters of the Mac's memory.
    private static let limit = GPU.maxRecommendedWorkingSetBytes() ?? .max

    /// Bytes that conversations may take in memory, if by now they take `size`: half of what the Mac has for
    /// them, so that other programs find room as well, and never more than was reserved for them. Of what MLX
    /// counts, `tables` bytes are only in the model's files.
    static func forConversations(taking size: Int, notCounting tables: Int, with options: Options) -> Int {
        let free = min(spare, limit - (Memory.activeMemory - tables))
        return min((size + free) / 2, reserve(for: options.contextLimit))
    }

    /// `released` bytes get free before the model loads.
    static func check(for model: URL, with options: Options, releasing released: Int = 0) throws {
        if options.isForced { return }
        let needed = try size(of: model) + reserve(for: options.contextLimit)
        let room = min(spare + released, limit)
        guard needed > room else { return }
        // The first number is rounded up and the other one down, so that they are never the same.
        let gigabyte = 1 << 30
        throw CommandError(
            """
            \(model.lastPathComponent) needs about \(needed / gigabyte + 1) GB of memory, but this Mac can \
            spare only about \(room / gigabyte) GB now. Close other programs, or use a smaller model or \
            context. With --force it loads anyway, but then the Mac may stop answering.
            """)
    }

    /// The same, for when a model may just have been dropped. macOS takes up to a second to have all of its
    /// memory back.
    static func wait(for model: URL, with options: Options) async throws {
        for _ in 0..<30 {
            if (try? check(for: model, with: options)) != nil { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        try check(for: model, with: options)
    }

    /// The bytes that `model` takes once it is loaded, with its MTP part.
    static func size(of model: URL) throws -> Int {
        try weights(in: model) + (Models.hasMTP(model) ? weights(in: Models.mtpFolder(of: model)) : 0)
    }

    /// The bytes that the weights in `folder` take once they are loaded.
    private static func weights(in folder: URL) throws -> Int {
        let files = try FileManager.default.contentsOfDirectory(
            at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)
        let tensors = try files.filter { $0.pathExtension == "safetensors" }.flatMap(tensors)
        let size = tensors.reduce(0) { $0 + $1.bytes }
        guard size > limit else { return size }
        // Of a model as large as this the library leaves the tables of embeddings in the files.
        return tensors.filter { !$0.name.contains("embed") }.reduce(0) { $0 + $1.bytes }
    }

    /// What a file says about its tensors at the beginning. If it says nothing, the library will tell why.
    private static func tensors(in file: URL) throws -> [(name: String, bytes: Int)] {
        struct Entry: Decodable {
            /// Missing in the entry about the file itself.
            let dataOffsets: [Int]?
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let start = try handle.read(upToCount: 8), start.count == 8 else { return [] }
        let length = start.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        guard length < 1_000_000_000, let header = try handle.read(upToCount: Int(length)) else { return [] }
        return try JSON.decode([String: Entry].self, from: header).compactMap { name, entry in
            guard let first = entry.dataOffsets?.first, let end = entry.dataOffsets?.last else { return nil }
            return (name, end - first)
        }
    }

    /// The bytes that are free or only keep files at hand, and half of those that programs use, because macOS
    /// can compress them.
    private static var spare: Int {
        var pages = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        // Any program may ask this, so it can't fail.
        _ = withUnsafeMutablePointer(to: &pages) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        // Pages read ahead count as free and as files.
        let free = Int(pages.free_count) - Int(pages.speculative_count)
        let files = Int(pages.external_page_count)
        let unneeded = Int(pages.purgeable_count)
        let programs = Int(pages.internal_page_count) - unneeded
        return (free + files + unneeded + programs / 2) * Int(getpagesize())
    }
}
