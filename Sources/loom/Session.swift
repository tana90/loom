import Foundation

/// A conversation, kept in ~/loom/sessions to go on with later. The name of the file says what it is about.
struct Session: Codable {
    private static let place = Loom.folder.appending(path: "sessions")

    /// Where the agent worked.
    let folder: String
    /// The first one has the instructions.
    let messages: [Message]
    let summaries: [String]
    /// Tokens that the model has to keep in mind.
    let size: Int
    /// What the user has called it, or else what it is about.
    var title: String?

    /// The names of all of them, the latest first.
    static func names() throws -> [String] {
        guard place.exists else { return [] }
        return try FileManager.default
            .contentsOfDirectory(
                at: place, includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "json" }
            .map { file in
                let date = try file.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
                return (name: file.deletingPathExtension().lastPathComponent, date: date ?? .distantPast)
            }
            .sorted { $0.date > $1.date }
            .map(\.name)
    }

    /// When it began, which `old` says if it has a name already, and its title or what the user wrote first.
    static func name(for text: String, insteadOf old: String? = nil) -> String {
        let now = Date.now.ISO8601Format(.init(timeZone: .current))
            .replacing("T", with: " ").replacing(":", with: ".")
        let words = text.replacing(#/[\/:\s]+/#, with: " ").trimmingCharacters(in: .whitespaces)
        return "\((old ?? now).prefix(19)) \(words.prefix(60))".trimmingCharacters(in: .whitespaces)
    }

    static func rename(_ old: String, to new: String) throws {
        if old != new { try FileManager.default.moveItem(at: file(old), to: file(new)) }
    }

    static func load(_ name: String) throws -> Session {
        try JSON.decode(Session.self, from: Data(contentsOf: file(name)))
    }

    /// What was said in the conversation that `file` keeps. Nil for any other file.
    @MainActor
    static func text(in file: URL) throws -> String? {
        guard isOne(file) else { return nil }
        return try load(file.deletingPathExtension().lastPathComponent).text
    }

    /// Whether `file` keeps a conversation.
    static func isOne(_ file: URL) -> Bool {
        file.pathExtension == "json"
            && file.deletingLastPathComponent().standardizedFileURL.path == place.standardizedFileURL.path
    }

    /// For reading, without what the tools returned.
    @MainActor
    private var text: String {
        let past = summaries.map { "What came before, in short:\n\($0)" }
        let said = messages.filter { $0.isFromLoom != true }.compactMap { message -> String? in
            switch message.role {
            case _ where message.isAside == true: return "User: \(Conversation.aside(in: message))"
            case "user": return "User: \(message.content)"
            case "assistant":
                let steps = (message.toolCalls ?? []).map { call in
                    "[\(Tools.step(for: call).map(\.text.string).joined(separator: " "))]"
                }
                return ([message.content] + steps).filter { !$0.isEmpty }.joined(separator: "\n")
            default: return nil
            }
        }
        return (["In the folder \(folder)"] + past + said).joined(separator: "\n\n")
    }

    func save(as name: String) throws {
        try FileManager.default.createDirectory(at: Self.place, withIntermediateDirectories: true)
        try JSON.encode(self).write(to: Self.file(name), options: .atomic)
    }

    /// When the one with this name was last saved, by whatever loom. Nil if there is none.
    static func date(of name: String) -> Date? {
        let values = try? file(name).resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate
    }

    /// Moves it to the Trash, where the user can get it back.
    static func delete(_ name: String) throws {
        try FileManager.default.trashItem(at: file(name), resultingItemURL: nil)
    }

    private static func file(_ name: String) -> URL { place.appending(path: "\(name).json") }
}
