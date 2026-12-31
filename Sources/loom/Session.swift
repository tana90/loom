import Foundation
import Synchronization

/// A conversation, kept in ~/loom/sessions to go on with later. Its file is encrypted, and doesn't show the
/// name, which says what the conversation is about. For the tools it is a file with that name.
struct Session: Codable {
    private static let place = Loom.folder.appending(path: "sessions")
    /// The names, by those of the files, which never get another one.
    private static let known = Mutex<[String: String]>([:])

    /// Where the agent worked.
    let folder: String
    /// The first one has the instructions.
    let messages: [Message]
    let summaries: [String]
    /// Tokens that the model has to keep in mind.
    let size: Int
    /// What the user has called it, or else what it is about.
    var title: String?

    /// The names of all that can be opened, the latest first. What keeps one of the others from it, `closed`
    /// tells.
    static func names() throws -> [String] { try files().compactMap { try? name(of: $0) } }

    /// The ids of the keys that they need, that of the latest first.
    static func keys() throws -> [Data] {
        try files().reduce(into: []) { keys, file in
            if let id = try? Vault.id(of: file), !keys.contains(id) { keys.append(id) }
        }
    }

    /// Those that can't be opened: how many need a key that this Mac doesn't have, and which others can't be
    /// read, each with the reason, such as a disk that begins to fail.
    static func closed() throws -> (locked: Int, problems: [String]) {
        try files().reduce(into: (0, [])) { closed, file in
            do {
                if try name(of: file) == nil { closed.locked += 1 }
            } catch {
                closed.problems.append(
                    "\(Loom.folderName)/sessions/\(file.lastPathComponent)\n\(describe(error))")
            }
        }
    }

    /// When it began, which `old` says if it has a name already, and its title or what the user wrote first.
    static func name(for text: String, insteadOf old: String? = nil) -> String {
        let now = Date.now.ISO8601Format(.init(timeZone: .current))
            .replacing("T", with: " ").replacing(":", with: ".")
        let words = text.replacing(#/[\/:\s]+/#, with: " ").trimmingCharacters(in: .whitespaces)
        return "\((old ?? now).prefix(19)) \(words.prefix(60))".trimmingCharacters(in: .whitespaces)
    }

    static func rename(_ old: String, to new: String) throws {
        if old == new { return }
        guard date(of: new) == nil else { throw CommandError("there is already a conversation \(new)") }
        let file = try file(old)
        try write(json(of: old), as: new, to: self.file(new))
        try FileManager.default.removeItem(at: file)
    }

    static func load(_ name: String) throws -> Session {
        try JSON.decode(Session.self, from: json(of: name))
    }

    func save(as name: String) throws { try Self.write(JSON.encode(self), as: name, to: Self.file(name)) }

    /// When the one with this name was last saved, by whatever loom. Nil if there is none.
    static func date(of name: String) -> Date? {
        let values = try? file(name).resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate
    }

    /// Moves it to the Trash, where the user can get it back. Returns what it is called there.
    static func delete(_ name: String) throws -> String {
        var place: NSURL?
        let file = try file(name)
        try FileManager.default.trashItem(at: file, resultingItemURL: &place)
        return place?.lastPathComponent ?? file.lastPathComponent
    }

    // MARK: - For the tools

    /// What was said in the conversation that `file` is. Nil for any other file.
    static func text(in file: URL) throws -> String? {
        try name(at: file).map { try load($0).text(called: $0) }
    }

    /// Whether `file` is a conversation.
    static func isOne(_ file: URL) -> Bool { (try? name(at: file)) != nil }

    /// What is in `folder`, if that is where the conversations are. Nil for any other one.
    static func listing(of folder: URL) throws -> [String]? {
        guard isPlace(folder) else { return nil }
        let names = try names()
        if names.isEmpty {
            // Otherwise it would seem as if there were none.
            for file in try files() where try name(of: file) == nil { throw Vault.Problem.locked }
        }
        return names.map { "\($0).json" }.sorted()
    }

    private static func isPlace(_ folder: URL) -> Bool {
        folder.lastPathComponent == place.lastPathComponent
            && folder.resolvingSymlinksInPath().path == place.resolvingSymlinksInPath().path
    }

    /// The name of the conversation that `file` is, either as the tools show it or as it is on the disk.
    private static func name(at file: URL) throws -> String? {
        guard ["json", "loom"].contains(file.pathExtension), isPlace(file.deletingLastPathComponent()) else {
            return nil
        }
        guard file.pathExtension == "loom" else {
            let name = file.deletingPathExtension().lastPathComponent
            return date(of: name) == nil ? nil : name
        }
        if !file.exists { return nil }
        guard let name = try name(of: file) else { throw Vault.Problem.locked }
        return name
    }

    /// For reading, without what the tools returned.
    private func text(called name: String) -> String {
        let past = summaries.map { "What came before, in short:\n\($0)" }
        let said = messages.filter { $0.isFromLoom != true }.compactMap { message -> String? in
            switch message.role {
            case _ where message.isAside == true: return "User: \(Conversation.aside(in: message))"
            case "user": return "User: \(message.content)"
            case "assistant":
                let steps = (message.toolCalls ?? []).map { call in
                    let (action, object) = Tools.words(for: call)
                    let lines = "\(action) \(object)".split(whereSeparator: \.isNewline)
                    return "[\(lines.joined(separator: " "))]"
                }
                return ([message.content] + steps).filter { !$0.isEmpty }.joined(separator: "\n")
            default: return nil
            }
        }
        return ([name, "In the folder \(folder)"] + past + said).joined(separator: "\n\n")
    }

    // MARK: - Files

    /// All of them, the latest first.
    private static func files() throws -> [URL] {
        guard place.exists else { return [] }
        return try FileManager.default
            .contentsOfDirectory(
                at: place, includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "loom" }
            .map { file in
                let date = try file.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
                return (file: file, date: date ?? .distantPast)
            }
            .sorted { $0.date > $1.date }
            .map(\.file)
    }

    /// Where one with this name goes.
    private static func newFile(_ name: String) throws -> URL {
        try place.appending(path: "\(Vault.lasting.get().code(for: name)).loom")
    }

    /// Where the one with this name is, or would be.
    private static func file(_ name: String) throws -> URL {
        let file = try newFile(name)
        // Only one with another key, such as from another Mac, is called in another way.
        return file.exists ? file : try files().first { (try? self.name(of: $0)) == name } ?? file
    }

    /// Nil if this Mac doesn't have the key.
    private static func name(of file: URL) throws -> String? {
        let code = file.deletingPathExtension().lastPathComponent
        if let name = known.withLock({ $0[code] }) { return name }
        do {
            var pieces = try Vault.Reader(file, as: .sessions)
            guard let name = try pieces?.next() else { return code }
            return known.withLock {
                let name = String(decoding: name, as: UTF8.self)
                $0[code] = name
                return name
            }
        } catch Vault.Problem.locked {
            return nil
        } catch Vault.Problem.damaged {
            // So the user can still delete it.
            return code
        }
    }

    private static func json(of name: String) throws -> Data {
        var pieces = try Vault.Reader(file(name), as: .sessions)
        // The first one is the name.
        guard try pieces?.next() != nil, let json = try pieces?.next() else { throw Vault.Problem.damaged }
        return json
    }

    private static func write(_ json: Data, as name: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let vault = try Vault.lasting.get()
        let pieces = try [Data(name.utf8), json].flatMap { try vault.seal($0, as: .sessions) }
        try pieces.reduce(vault.head, +).write(to: file, options: .atomic)
    }
}
