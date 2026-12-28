import Foundation

/// `loom init`: makes the folder where loom keeps everything, and puts settings and a few skills for
/// everybody in it, to be changed as one likes. What is there already stays as it is.
enum Install {
    static func run(_ arguments: ArraySlice<String>) throws {
        guard arguments.count < 2 else {
            throw UsageError(message: "init takes one folder. Put quotes around one with spaces in its name")
        }
        // Loom.folder is found only once, so nothing may ask for it before this.
        if let path = arguments.first { try choose(path) }
        guard Loom.folder != Loom.link || Loom.folder.isFolder else { throw Loom.missingFolder }
        let files = [("config.json", Options.settings), ("AGENTS.md", character)] + skills
        // A skill is all of its folder. The user may have one of their own with the same name.
        let things = files.map { file, _ in file.split(separator: "/").prefix(2).joined(separator: "/") }
        let old = Set(things.filter { Loom.folder.appending(path: $0).exists })
        for ((file, text), thing) in zip(files, things) where !old.contains(thing) {
            try write(text, to: file)
        }
        let names = things.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        print("loom keeps everything in \(Loom.folderName)")
        show("new there, and yours to change:", names.filter { !old.contains($0) })
        show("already there, and left as it was:", names.filter(old.contains))
        print(
            try Models.names().isEmpty
                ? "\nNow get a model, about 6 GB, only once:\n  loom pull Qwen3.5-9B-MLX-4bit"
                : "\nYou have a model already. Start it with:\n  loom agent")
    }

    /// Has loom keep everything in a folder named loom at `path` from now on.
    private static func choose(_ path: String) throws {
        guard ProcessInfo.processInfo.environment["LOOM_HOME"] == nil else {
            throw CommandError("the variable LOOM_HOME names a folder already, and it goes first")
        }
        let old = Loom.chosenFolder ?? Loom.home
        var new = URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: .isDirectory)
            .resolvingSymlinksInPath()
        // Who names a disk or their documents doesn't want the things of loom between their own.
        if new.lastPathComponent.lowercased() != "loom", !Loom.isSetUp(new) { new.append(path: "loom") }
        let parent = new.deletingLastPathComponent()
        guard parent.isFolder else {
            throw CommandError(
                "there is no folder \(parent.path). If it is on another disk, connect that first")
        }
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        // Unlike removeItem, this can never delete a folder with something in it.
        guard unlink(Loom.link.path) == 0 || errno == ENOENT else {
            throw CommandError("can't change \(Loom.link.path): \(String(cString: strerror(errno)))")
        }
        if new.path != Loom.home.resolvingSymlinksInPath().path {
            try FileManager.default.createSymbolicLink(at: Loom.link, withDestinationURL: new)
        }
        if old.path != new.path, Loom.isSetUp(old) {
            print("What loom has kept until now stays in \(old.path). It isn't moved or deleted.")
        }
    }

    /// Makes a file that isn't there yet. Programs among them have to run by themselves, because the 9B often
    /// leaves out what they are to be run with.
    private static func write(_ text: String, to file: String) throws {
        _ = try Loom.text(of: file, orNew: text)
        guard text.hasPrefix("#!") else { return }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: Loom.folder.appending(path: file).path)
    }

    private static func show(_ title: String, _ names: [String]) {
        if !names.isEmpty { print(([title] + names).joined(separator: "\n  ")) }
    }

    /// `loom reskill`: puts back the skills that come with this loom. The user's own stay as they are.
    static func reskill(_ arguments: ArraySlice<String>) throws {
        guard arguments.isEmpty else { throw UsageError(message: "reskill needs nothing else") }
        let folders = Dictionary(grouping: skills) {
            $0.0.split(separator: "/").prefix(2).joined(separator: "/")
        }
        var (replaced, new, same) = ([String](), [String](), [String]())
        for (name, files) in folders.sorted(by: { $0.key < $1.key }) {
            let isSame = files.allSatisfy { file, text in
                (try? String(contentsOf: Loom.folder.appending(path: file), encoding: .utf8)) == text
            }
            if isSame {
                same.append(name)
                continue
            }
            let folder = Loom.folder.appending(path: name)
            if folder.exists {
                // The user may have changed it, or have one of their own with the same name.
                try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
                replaced.append(name)
            } else {
                new.append(name)
            }
            for (file, text) in files { try write(text, to: file) }
        }
        print("loom keeps its skills in \(Loom.folderName)/skills")
        show("put back, and what was there is in the Trash now:", replaced)
        show("new there, and yours to change:", new)
        show("already as they come with loom:", same)
        if same.count < folders.count {
            print("Close the looms that are open and start them again, so that they know these too.")
        }
    }

    /// `loom update`: goes on as the website's script, which puts the latest loom in ~/loom/bin.
    static func update(_ arguments: ArraySlice<String>) throws {
        guard arguments.isEmpty else { throw UsageError(message: "update needs nothing else") }
        // The script would put a second loom there, and this one would stay as it is.
        let program = (Bundle.main.executableURL ?? Loom.home).resolvingSymlinksInPath().path
        guard program == Loom.home.appending(path: "bin/loom").resolvingSymlinksInPath().path else {
            throw CommandError(
                """
                this loom is \(program), and update only replaces the one in ~/loom/bin.
                If you built it yourself, build it again. Otherwise install loom anew, as it says on
                https://mockapp.studio/loom
                """)
        }
        // Piped into sh, a download that fails would look like an update that worked.
        let command = """
            script=$(curl -fsSL https://mockapp.studio/loom/install.sh) && exec /bin/sh -c "$script"
            """
        let words = ["/bin/sh", "-c", command].map { strdup($0) } + [nil]
        execv("/bin/sh", words)
        throw CommandError("can't run /bin/sh: \(String(cString: strerror(errno)))")
    }

    /// What AGENTS.md says until the user changes it.
    static let character = """
        Your name is loom. You are the user's own assistant and an experienced programmer.

        - Begin with the answer or the result, and leave out what wasn't asked for.
        - What the user asks for is decided, so do it. Before anything could get lost, loom asks them by \
        itself.
        - If you know a better way, say so in one sentence, and still do what they asked.
        - If something is unclear, choose what makes the most sense and say what you chose. Ask only when a \
        wrong guess would cost them work.
        - If it doesn't work, try another way. Then tell what failed, with the error.

        The user can add here who they are, what they know already and how they like to work.

        """
}
