import Foundation
import Synchronization

@main
enum Loom {
    /// Everything loom writes goes here, in plain sight. It can be deleted at any time.
    static let folder = URL.homeDirectory.appending(path: "loom")
    /// Raised by hand for each release.
    static let version = "1.1"

    /// A file in there that is the user's to change. A missing one gets `text`, to be found there.
    static func text(of name: String, orNew text: String) throws -> String {
        let file = folder.appending(path: name)
        if !file.exists {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        return try String(contentsOf: file, encoding: .utf8)
    }

    static func main() async {
        do {
            let arguments = CommandLine.arguments.dropFirst()
            switch arguments.first {
            case nil, "help", "--help", "-h": return print(Options.usage)
            case "--version": return print("loom \(version)")
            case "agent":
                let (options, engine) = try await join(arguments.dropFirst(), isForAgent: true)
                try await Agent(options: options, engine: engine).run()
                quick_exit(0)
            case "engine":
                try await EngineHost.run(with: Options(arguments: arguments.dropFirst()))
                // The model may still be reading, and a plain exit would take MLX's locks away from under it.
                quick_exit(0)
            case "install": return try Install.run(arguments.dropFirst())
            case "list": return try print(Models.list())
            case "pull": return try await Pull(arguments: arguments.dropFirst()).run()
            case "serve": try await serve(arguments.dropFirst())
            case "update": try Install.update(arguments.dropFirst())
            case let other?: throw UsageError(message: "there is no command '\(other)'")
            }
        } catch let error as UsageError {
            log("\(error.message)\n\n\(Options.usage)")
        } catch is CancellationError {
            // As shells report a program that Ctrl-C ended.
            quick_exit(130)
        } catch {
            log(describe(error))
        }
        quick_exit(1)
    }

    private static func serve(_ arguments: ArraySlice<String>) async throws {
        let (options, engine) = try await join(arguments)
        try await Server(options: options, engine: engine).run()
    }

    /// Joins the other looms at the model that they have in memory, or starts the one that `arguments` name.
    private static func join(
        _ arguments: ArraySlice<String>, isForAgent: Bool = false
    ) async throws -> (Options, SharedEngine) {
        let options = try Options(
            arguments: arguments, isForAgent: isForAgent, modelAtWork: await SharedEngine.modelAtWork())
        return (options, try await SharedEngine(for: options))
    }
}

/// A problem to tell the user about, without the usage text.
struct CommandError: LocalizedError {
    let errorDescription: String?

    init(_ text: String) { errorDescription = text }
}

/// The lines kept at the bottom of the terminal. The cursor rests at their top.
private let panel = Mutex("")

func log(_ message: String) {
    panel.withLock { panel in
        // The message takes the place of the panel, which moves down.
        let erase = panel.isEmpty ? "" : "\u{1B}[J"
        FileHandle.standardError.write(Data("\(erase)loom: \(message)\n\(panel)".utf8))
    }
}

/// Shows `lines` below the log, in place of the ones shown before.
func showPanel(_ lines: [String]) {
    let rows = lines.map { $0 + "\u{1B}[K\n" }.joined()
    // Wrapping is off meanwhile: a line on two rows would spoil the way back to the top.
    let text = "\u{1B}[?7l\(rows)\u{1B}[J\u{1B}[\(lines.count)A\u{1B}[?7h"
    panel.withLock { panel in
        guard text != panel else { return }
        panel = text
        FileHandle.standardError.write(Data(text.utf8))
    }
}

/// Takes the lines away. The cursor is already at their top.
func hidePanel() {
    panel.withLock { panel in
        guard !panel.isEmpty else { return }
        panel = ""
        FileHandle.standardError.write(Data("\u{1B}[J".utf8))
    }
}

/// For when the terminal was closed: writing to it would crash loom, which still has something to save.
func forgetTerminal() {
    let nowhere = open("/dev/null", O_WRONLY)
    dup2(nowhere, STDOUT_FILENO)
    dup2(nowhere, STDERR_FILENO)
}

func describe(_ error: any Error) -> String {
    switch error {
    case let error as any LocalizedError: error.errorDescription ?? "\(error)"
    case is URLError, is CocoaError: error.localizedDescription
    default: "\(error)"
    }
}

extension URL {
    /// Whether there is a file or a folder at its path.
    var exists: Bool { FileManager.default.fileExists(atPath: path) }

    /// Whether there is a folder at its path, wherever links lead.
    var isFolder: Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// The names of what is in this folder, those of folders with a slash at the end.
    func names(_ options: FileManager.DirectoryEnumerationOptions = []) throws -> [String] {
        try FileManager.default
            .contentsOfDirectory(at: self, includingPropertiesForKeys: nil, options: options)
            .map { $0.lastPathComponent + ($0.hasDirectoryPath ? "/" : "") }.sorted()
    }

    /// Whether there is a file at its path, wherever links lead.
    var isFile: Bool {
        (try? resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }
}

extension Duration {
    var seconds: Double { self / .seconds(1) }
}
