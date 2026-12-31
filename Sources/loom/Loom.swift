import Foundation
import Synchronization

@main
enum Loom {
    /// Where loom keeps everything unless the user chose another folder. Then nothing may be made here.
    static let home = URL.homeDirectory.appending(path: "loom")
    /// Leads to the folder that the user chose with `loom init`, if that isn't `home`. The names of disks
    /// often have spaces, which models forget to quote, and this path has none.
    static let link = URL.homeDirectory.appending(path: ".loom")
    /// Everything loom writes goes here, in plain sight. It can be deleted at any time. The variable
    /// LOOM_HOME goes first, to use another one only for once.
    static let folder: URL = {
        guard let path = ProcessInfo.processInfo.environment["LOOM_HOME"], !path.isEmpty else {
            return chosenFolder == nil ? home : link
        }
        let full = (path as NSString).expandingTildeInPath
        return URL(filePath: full, directoryHint: .isDirectory).standardizedFileURL
    }()
    /// For the user, who knows it by the name of its disk.
    static let folderName = name(of: folder == link ? chosenFolder ?? folder : folder)
    /// For the model and its commands.
    static let folderPath = name(of: folder)
    /// Where `link` leads, also when the disk isn't connected.
    static var chosenFolder: URL? {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    /// Short, wide enough for any window, and without words that only programmers know.
    private static let firstSteps = """
        not set up yet. Type these lines one after the other, and press enter after each:

          loom init                        makes a folder for all that loom keeps
          loom pull Qwen3.5-9B-MLX-4bit    gets a model, about 6 GB, only once
          loom agent                       starts it

        Is there little room on this Mac? Then keep it all on another disk. For the
        first line, type loom init and a space, drag the disk from the Finder into
        this window, and press enter.
        """

    /// Raised by hand for each release.
    static let version = "1.3.6"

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
            case nil:
                print(Options.usage)
                // Last, where a new user looks first.
                do { try checkFolder() } catch {
                    print()
                    log(describe(error))
                }
                return
            case "help", "--help", "-h": return print(Options.usage)
            case "--version": return print("loom \(version)")
            case "init": return try Install.run(arguments.dropFirst())
            case "update": try Install.update(arguments.dropFirst())
            case "engine":
                try await EngineHost.run(with: Options(arguments: arguments.dropFirst()))
                // The model may still be reading, and a plain exit would take MLX's locks away from under it.
                quick_exit(0)
            case "record": return try Shell.record(in: arguments.dropFirst().first ?? "")
            case let command?:
                try checkFolder()
                return try await run(command, with: arguments.dropFirst())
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

    private static func run(_ command: String, with arguments: ArraySlice<String>) async throws {
        switch command {
        case "list": print(try Models.list())
        case "pull": try await Pull(arguments: arguments).run()
        case "reskill": try Install.reskill(arguments)
        case "serve":
            let (options, engine) = try await join(arguments)
            try await Server(options: options, engine: engine).run()
        case "where": print(folder.resolvingSymlinksInPath().path)
        case "key": try await Vault.run(arguments)
        default:
            guard command == "agent" || FileManager.default.changeCurrentDirectoryPath(command) else {
                throw UsageError(message: "there is no command or folder '\(command)'")
            }
            let (options, engine) = try await join(arguments, isForAgent: true)
            try await Agent(options: options, engine: engine).run()
            quick_exit(0)
        }
    }

    /// Whether loom has its things in `folder`. Some of them the user may have deleted, and a project can
    /// have one of the same name.
    static func isSetUp(_ folder: URL) -> Bool {
        ["AGENTS.md", "config.json", "models", "skills"].count { folder.appending(path: $0).exists } > 1
    }

    /// Throws when loom has no place for its things yet, or the disk with them isn't there, which otherwise
    /// would look as if all was lost.
    private static func checkFolder() throws {
        guard folder == home || folder.isFolder else { throw missingFolder }
        guard isSetUp(folder) else { throw CommandError(firstSteps) }
    }

    static var missingFolder: CommandError {
        CommandError(
            """
            can't find \(folderName), where your models and conversations are.
            Is that on another disk? Connect it and try again. Nothing is lost.
            To begin anew on this Mac instead: loom init ~/loom
            """)
    }

    private static func name(of folder: URL) -> String {
        (folder.path as NSString).abbreviatingWithTildeInPath
    }

    /// Does `work` while no other loom does something in that folder in the same way.
    static func alone<Value>(in folder: URL, _ work: () throws -> Value) rethrows -> Value {
        // The lock goes with this, however loom ends.
        let folder = open(folder.path, O_RDONLY | O_CLOEXEC)
        defer { close(folder) }
        flock(folder, LOCK_EX)
        return try work()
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
            .contentsOfDirectory(
                at: resolvingSymlinksInPath(), includingPropertiesForKeys: nil, options: options)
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
