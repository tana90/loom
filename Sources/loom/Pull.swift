import CryptoKit
import Foundation

/// Downloads a model from Hugging Face. Run again, it continues from what is already on disk.
struct Pull {
    private struct Listing: Decodable {
        struct File: Decodable {
            struct LFS: Decodable {
                let sha256: String
            }

            let rfilename: String
            let size: Int
            /// Only large files have it.
            let lfs: LFS?
        }

        /// The commit. Asking for it by name keeps all files from the same version of the model.
        let sha: String
        let siblings: [File]
    }

    /// Files from one repository that belong in one folder.
    private struct Part {
        let repository: String
        let revision: String
        let folder: URL
        let files: [Listing.File]
    }

    private static let site = URL(string: "https://huggingface.co")!
    private static let pieceSize = 32 << 20

    private let repository: String
    private let folder: URL
    /// What `loom serve` finds the model by.
    private let startName: String
    // The shared session would leave a cache in ~/Library.
    private let session = URLSession(configuration: .ephemeral)

    init(arguments: ArraySlice<String>) throws {
        let name = arguments.first ?? ""
        // mlx-community is where models converted for MLX usually are.
        repository = name.contains("/") ? name : "mlx-community/\(name)"
        guard 1...2 ~= arguments.count,
            let match = repository.wholeMatch(of: #/\w[\w.\-]*/(\w[\w.\-]*)/#)
        else {
            throw UsageError(message: "pull needs one model, like Qwen3.5-9B-MLX-4bit")
        }
        let place = try arguments.dropFirst().first.map(Place.folder)
        folder = (place ?? Models.folder).appending(path: match.1)
        startName = arguments.dropFirst().first.map { "\($0)/\(match.1)" } ?? String(match.1)
    }

    func run() async throws {
        var parts: [Part] = []
        if let mtp = MTP.repository(for: folder.lastPathComponent) {
            let folder = Models.mtpFolder(of: folder)
            parts.append(
                try await part(of: mtp, for: folder) { $0 == "config.json" || $0.hasSuffix(".safetensors") })
        }
        parts.append(
            try await part(of: repository, for: folder) { name in
                // What MLX and the tokenizer read.
                [".safetensors", ".json", ".jinja"].contains { name.hasSuffix($0) }
            })
        let progress = DownloadProgress(
            total: parts.flatMap(\.files).reduce(0) { $0 + $1.size },
            saved: try parts.reduce(0) { try $0 + bytesOnDisk(of: $1) })
        do {
            // The end of this scope, also with an error, stops the bar before anything else is printed.
            async let _: Void = progress.run()
            for part in parts {
                try FileManager.default.createDirectory(at: part.folder, withIntermediateDirectories: true)
                for file in part.files {
                    try await download(file, of: part, progress: progress)
                }
            }
        }
        log("ready, start it with: loom serve \(startName)")
    }

    private func part(
        of repository: String, for folder: URL, needs isNeeded: (String) -> Bool
    ) async throws -> Part {
        let address = Self.site.appending(path: "api/models/\(repository)")
            .appending(queryItems: [URLQueryItem(name: "blobs", value: "true")])
        let listing = try await JSONDecoder().decode(Listing.self, from: get(address, from: repository))
        // Subfolders hold extras for other programs.
        let needed = listing.siblings.filter { !$0.rfilename.contains("/") && isNeeded($0.rfilename) }
        let config = needed.filter { $0.rfilename == "config.json" }
        let others = needed.filter { $0.rfilename != "config.json" }
        guard !config.isEmpty, others.contains(where: { $0.rfilename.hasSuffix(".safetensors") }) else {
            throw CommandError("\(repository) has no config.json or no .safetensors files")
        }
        // loom refuses a folder without config.json, so with that file last it can't start half a model.
        return Part(
            repository: repository, revision: listing.sha, folder: folder, files: others + config)
    }

    /// What `download` will find there already. It fetches the small files again.
    private func bytesOnDisk(of part: Part) throws -> Int {
        try part.files.filter { $0.lfs != nil }.reduce(0) { sum, file in
            let target = part.folder.appending(path: file.rfilename)
            guard target.exists else { return sum }
            return sum + min(try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0, file.size)
        }
    }

    private func download(
        _ file: Listing.File, of part: Part, progress: DownloadProgress
    ) async throws {
        let source = Self.site
            .appending(path: "\(part.repository)/resolve/\(part.revision)/\(file.rfilename)")
        let target = part.folder.appending(path: file.rfilename)
        guard let checksum = file.lfs?.sha256 else {
            // Small files have no SHA-256 to hold an earlier copy against, and fetching them again is cheap.
            try await get(source, from: part.repository).write(to: target, options: .atomic)
            return progress.add(file.size)
        }
        if !target.exists { try Data().write(to: target) }
        let handle = try FileHandle(forUpdating: target)
        var hasher = SHA256()
        var position = 0
        while position < file.size {
            let length = min(Self.pieceSize, file.size - position)
            // The pool frees each piece at once; without it a whole file could pile up in memory.
            var piece = try autoreleasepool { try handle.read(upToCount: length) } ?? Data()
            if piece.isEmpty {
                piece = try await get(
                    source, from: part.repository, range: position..<position + length, progress: progress)
                try handle.write(contentsOf: piece)
                progress.add(piece.count)
            }
            hasher.update(data: piece)
            position += piece.count
        }
        guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == checksum else {
            try FileManager.default.removeItem(at: target)
            throw CommandError(
                "\(file.rfilename) was damaged, so it was deleted. "
                    + "Run the same command to download it again.")
        }
    }

    private func get(
        _ url: URL, from repository: String, range: Range<Int>? = nil, progress: DownloadProgress? = nil
    ) async throws -> Data {
        var request = URLRequest(url: url)
        if let range {
            request.setValue(
                "bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            // The range has to count the file's own bytes, not compressed ones.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: progress)
        } catch let error as URLError {
            throw CommandError("\(error.localizedDescription) Run the same command to continue.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200 where range == nil, 206 where data.count == range?.count:
            return data
        case 401, 403, 404:
            throw CommandError("Hugging Face has no public model \(repository)")
        default:
            throw CommandError("Hugging Face answered with status \(status) and \(data.count) bytes")
        }
    }
}
