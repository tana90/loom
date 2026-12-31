import Foundation

/// Plain copies of the encrypted files that a command names, because no program but loom can read those.
struct Loan {
    private struct Copy {
        let file: URL
        let place: URL
        let data: Data
    }

    /// For the copies of this loom.
    static let place = FileManager.default.temporaryDirectory.appending(path: "loom-\(getpid())")

    /// The command, with the copies in place of the files.
    private(set) var command: String
    /// Whether it names files, or their folder, in a way for which there are no copies. It can't read those.
    private(set) var isIncomplete = false
    private var copies: [Copy] = []
    private let folder = place.appending(path: UUID().uuidString)

    init(for command: String, among files: [URL]) throws {
        self.command = command
        // A copy would lie there in the open. The file itself can go as it is.
        if Self.isForTrash(command) { return }
        for file in files where command.contains(file.lastPathComponent) {
            let place = folder.appending(path: file.lastPathComponent)
            let changed = Self.replacing(file, with: place, in: self.command)
            if changed == self.command {
                isIncomplete = true
                continue
            }
            self.command = changed
            let copy = Copy(file: file, place: place, data: try Vault.data(of: file))
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try copy.data.write(to: copy.place)
            copies.append(copy)
        }
        // Such as after cd, or with *.txt behind it.
        let folders = Set(files.map { $0.deletingLastPathComponent() })
        if folders.contains(where: { Self.replacing($0, with: folder, in: self.command) != self.command }) {
            isIncomplete = true
        }
    }

    /// Whether `command` moves something to the Trash, in one of the ways that models know.
    private static func isForTrash(_ command: String) -> Bool {
        let ways = #/
            (?: ^ | [;|&\(\{`\n] | -c\s*["'] | \b(?:do|then|else|sudo|exec|xargs[^;|&\n]*)\s )
            \s* (?:\S+\/)? trash (?:\s|$)
            | \.Trash\b | trashItem | Finder\b [\s\S]*? delete\b
            /#
        return command.contains(ways)
    }

    /// `command` with `copy` wherever it names `file`, but not where that is only a part of a longer path. If
    /// `file` is a folder, what is in there may follow.
    private static func replacing(_ file: URL, with copy: URL, in command: String) -> String {
        let end = file.hasDirectoryPath ? #"(?![\w.-])"# : #"(?![\w.\/-])"#
        return paths(of: file).reduce(command) { command, path in
            command.replacingOccurrences(
                of: #"(?<![\w.\/~}-])"# + NSRegularExpression.escapedPattern(for: path) + end,
                with: NSRegularExpression.escapedTemplate(for: copy.path), options: .regularExpression)
        }
    }

    /// All ways in which a command may say where `file` is.
    private static func paths(of file: URL) -> [String] {
        let home = URL.homeDirectory.path
        return Set([file.path, file.resolvingSymlinksInPath().path]).flatMap { path in
            let short = path.hasPrefix("\(home)/") ? ["~", "$HOME", "${HOME}"] : []
            return ([path] + short.map { $0 + path.dropFirst(home.count) })
                .flatMap { [$0, $0.replacing(" ", with: "\\ ")] }
        }
    }

    /// `text` with the files in place of the copies, and without what an encrypted file has in it.
    func restored(_ text: String) -> String {
        let end = isIncomplete ? text.range(of: Vault.notice)?.upperBound : nil
        return copies.reduce(String(text[..<(end ?? text.endIndex)])) { text, copy in
            text.replacing("/private\(copy.place.path)", with: copy.file.path)
                .replacing(copy.place.path, with: copy.file.path)
        }
    }

    /// Does to the files what the command has done to the copies.
    func giveBack() throws {
        for copy in copies {
            guard copy.place.exists else {
                try FileManager.default.removeItem(at: copy.file)
                continue
            }
            let data = try Data(contentsOf: copy.place)
            if data != copy.data { try Vault.write(data, to: copy.file) }
        }
    }

    /// Deletes the copies, but not at once: an app that `open` has started may only now begin to read them.
    func end() {
        if copies.isEmpty { return }
        Task { [folder] in
            try? await Task.sleep(for: .seconds(10))
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Deletes those of all commands, and what else is there.
    static func endAll() { try? FileManager.default.removeItem(at: place) }

    /// Deletes those of looms that were killed and couldn't do it.
    static func endOld() throws {
        let all = FileManager.default.temporaryDirectory
        for name in try FileManager.default.contentsOfDirectory(atPath: all.path) {
            let process = name.wholeMatch(of: #/loom-(\d+)/#).flatMap { pid_t($0.1) }
            guard let process, kill(process, 0) != 0 else { continue }
            try FileManager.default.removeItem(at: all.appending(path: name))
        }
    }
}
