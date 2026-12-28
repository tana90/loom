import Foundation
import MLXLMCommon

/// The models in `~/loom/models`.
enum Models {
    static let folder = Loom.folder.appending(path: "models")

    private static let emptyNote = "no models yet, get one with: loom pull Qwen3.5-9B-MLX-4bit"

    /// Where the model is that `text` means: a part of its name, its path or its address on the network.
    static func folder(for text: String) throws -> URL {
        let model = try text.contains("/") ? Place.folder(at: text) : find(text)
        guard isReady(model) else {
            throw CommandError("no model in \(model.path): config.json is missing")
        }
        return model
    }

    /// The names of those that can be started.
    static func names() throws -> [String] {
        try all().filter(isReady).map(\.lastPathComponent)
    }

    /// Finds a model by its name or by a part that no other name has. Empty text finds the only model.
    private static func find(_ text: String) throws -> URL {
        let models = try all()
        guard !models.isEmpty else { throw CommandError(emptyNote) }
        let ready = models.filter(isReady)
        // A full name wins, even if a longer one contains it.
        if let model = ready.first(where: { $0.lastPathComponent == text }) { return model }
        let matches = ready.filter {
            text.isEmpty || $0.lastPathComponent.localizedCaseInsensitiveContains(text)
        }
        if matches.count == 1 { return matches[0] }
        let problem =
            if ready.isEmpty {
                "no model is complete yet"
            } else if text.isEmpty {
                """
                you have more than one model. Write the name of one at the end, such as:
                  loom agent \(ready[0].lastPathComponent)
                """
            } else {
                matches.isEmpty ? "no model is called '\(text)'" : "'\(text)' fits more than one model"
            }
        throw CommandError("\(problem)\n\nThese are there:\n\(try list())")
    }

    /// One line for each model, with its size on disk.
    static func list() throws -> String {
        let models = try all()
        guard !models.isEmpty else { return emptyNote }
        let width = models.map(\.lastPathComponent.count).max() ?? 0
        return try models.map { model in
            let name = model.lastPathComponent.padding(toLength: width + 3, withPad: " ", startingAt: 0)
            guard isReady(model) else { return name + "unfinished, pull it again to continue" }
            return try name + size(of: model).formatted(.byteCount(style: .file))
                + (hasMTP(model) ? ", with MTP" : "") + (canSee(model) ? ", sees pictures" : "")
        }.joined(separator: "\n")
    }

    /// `loom pull` saves config.json last, so a folder without it isn't a whole model.
    static func isReady(_ model: URL) -> Bool {
        model.appending(path: "config.json").exists
    }

    /// Where a model keeps its MTP layer.
    static func mtpFolder(of model: URL) -> URL {
        model.appending(path: "mtp")
    }

    static func hasMTP(_ model: URL) -> Bool {
        isReady(mtpFolder(of: model))
    }

    /// Whether loom can show pictures to a model. The library also has others that see, but each wants to be
    /// told in its own way where in the conversation a picture is.
    static func canSee(_ model: URL) throws -> Bool {
        struct Config: Decodable {
            let modelType: String
            let visionConfig: JSONValue?
        }
        let config = try JSON.decode(
            Config.self, from: Data(contentsOf: model.appending(path: "config.json")))
        // Versions of a model that were cut down to text come without this file.
        let settings = model.appending(path: "preprocessor_config.json")
        return ["qwen3_5", "qwen3_5_moe", "qwen3_8", "qwen3_8_moe", "qwen4_moe"].contains(config.modelType)
            && config.visionConfig != nil && settings.exists
    }

    /// Also those on another disk that the folder has only links to.
    private static func all() throws -> [URL] {
        guard folder.exists else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { !$0.hasPrefix(".") && folder.appending(path: $0).isFolder }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { folder.appending(path: $0, directoryHint: .isDirectory) }
    }

    private static func size(of item: URL) throws -> Int {
        let item = item.resolvingSymlinksInPath()
        guard item.isFolder else {
            return try item.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        return try FileManager.default
            .contentsOfDirectory(at: item, includingPropertiesForKeys: nil)
            .reduce(0) { try $0 + size(of: $1) }
    }
}
