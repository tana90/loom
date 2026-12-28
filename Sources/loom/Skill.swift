import Foundation

/// Instructions for a kind of work, which the user keeps in ~/loom/skills/<name>/SKILL.md. The model knows
/// from the start only what each is for, and gets the rest when it asks for it.
struct Skill {
    let name: String
    /// The description at the head of the file.
    let purpose: String
    let file: URL

    /// How the model asks for it.
    func call() throws -> ChatResponse.ToolCall {
        let arguments = String(decoding: try JSON.encode(["name": name]), as: UTF8.self)
        return .init(index: 0, id: "call_skill_\(name)", function: .init(name: "skill", arguments: arguments))
    }

    static func all() throws -> [Skill] {
        let folder = Loom.folder.appending(path: "skills")
        guard folder.exists else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted().compactMap { name in
            let file = folder.appending(path: "\(name)/SKILL.md")
            guard file.exists else { return nil }
            // YAML lets a value go on over indented lines, with a mark before them.
            let description = #/\ndescription:\s*(?:[>|][+-]?\s)?(.*(?:\n[ \t]+.*)*)/#
            let purpose = try String(contentsOf: file, encoding: .utf8).firstMatch(of: description)?.1 ?? ""
            return Skill(
                name: name,
                purpose: purpose.split(whereSeparator: \.isWhitespace).joined(separator: " "), file: file)
        }
    }
}
