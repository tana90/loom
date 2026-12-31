import CryptoKit
import Foundation

/// Many things that need the same work, such as the files of a project, in parts of which a helper takes one
/// each. The answers are kept in ~/loom/answers, encrypted, so that nothing has to be done twice.
struct Worklist {
    static let place = Vault.place.appending(path: "answers")

    /// A thing from the list. A long file is more than one.
    struct Piece {
        let thing: String
        /// Also tells which lines, if there are others.
        let name: String
        /// What the file says, or only the thing itself.
        let text: String
        /// Nil when it is no file.
        let known: Known?
        /// Another one as soon as the file changes.
        var id: String { Worklist.id(of: name + text) }
    }

    struct Part {
        fileprivate(set) var pieces: [Piece]
        /// Which one in the list its first piece is.
        fileprivate let place: Int

        var name: String { pieces.map(\.name).joined(separator: ", ") }
        /// The same, but short.
        var title: String {
            pieces.count == 1 ? pieces[0].name : "\(pieces[0].name) and \(pieces.count - 1) more"
        }
        var text: String { pieces.map(\.text).joined() }
        var hasFiles: Bool { pieces[0].known != nil }
    }

    /// What was answered for a part.
    private struct Entry: Codable {
        /// The ids of its pieces, with a space between two.
        let part: String
        let lines: [String]
    }

    /// What no helper had done when the call began.
    private(set) var parts: [Part]
    /// Where the answers can be read.
    let file: URL
    /// An entry in each line, for all parts that were ever done for this task.
    private let entries: URL
    /// By the places of the parts, also those from earlier calls.
    private var lines: [Int: [String]] = [:]
    /// Where the paths in the list begin.
    private let folder: URL
    private let partSize: Int

    /// All parts, with those from earlier calls.
    let count: Int
    var doneCount: Int { lines.count }
    var answers: [String] { lines.sorted { $0.key < $1.key }.flatMap(\.value) }

    init(_ things: [String], in folder: URL, for task: String, partSize: Int) throws {
        (self.folder, self.partSize) = (folder, partSize)
        let place = Self.place
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        entries = place.appending(path: "\(Self.id(of: task)).jsonl")
        let call = ([task, folder.path] + things).joined(separator: "\n")
        file = place.appending(path: "\(Self.id(of: call)).txt")
        let earlier = String(decoding: try Self.earlier(in: entries), as: UTF8.self)

        var seen: Set<String> = []
        let pieces = things.filter { seen.insert($0).inserted }
            .flatMap { Self.pieces(of: $0, in: folder, size: partSize) }
        let places = Dictionary(zip(pieces.map(\.id), pieces.indices)) { first, _ in first }
        var done: Set<String> = []
        // The latest answer comes first, should there be two for the same file.
        for line in Self.lines(of: earlier).reversed() {
            // One has no end if loom was killed while it wrote. That part is done again.
            guard let entry = try? JSON.decode(Entry.self, from: Data(line.utf8)) else { continue }
            let ids = entry.part.split(separator: " ").map(String.init)
            // Once one of its files has changed, nobody knows which of the lines still hold.
            let known = ids.compactMap { places[$0] }
            guard let first = known.min(), known.count == ids.count, done.isDisjoint(with: ids) else {
                continue
            }
            lines[first] = entry.lines
            done.formUnion(ids)
        }
        parts = Self.parts(of: zip(pieces.indices, pieces).filter { !done.contains($1.id) }, size: partSize)
        count = lines.count + parts.count
    }

    /// What `entries` has so far. When it is damaged, or its key is on another Mac or lost, that work is done
    /// again.
    private static func earlier(in entries: URL) throws -> Data {
        do {
            return entries.exists ? try Vault.data(of: entries) : Data()
        } catch is Vault.Problem {
            return Data()
        }
    }

    private static func id(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Without the empty ones.
    static func lines(of text: String) -> [String] {
        text.components(separatedBy: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
    }

    /// What a helper answered, line by line. If it has nothing to tell, it says none, and often also why.
    static func answers(in text: String) -> [String] {
        let nothing = #/\W*none\s*([^\w\s].*)?/#.ignoresCase()
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        if let first = lines.first, first.wholeMatch(of: nothing) != nil { return [] }
        return lines.filter { $0.wholeMatch(of: nothing) == nil }
    }

    func isDone(_ index: Int) -> Bool { lines[parts[index].place] != nil }

    /// Reads the files of a part again, because its turn can come hours after the list was made. Pieces of a
    /// long file stay as they are: helpers who changed other lines in it may have moved these.
    mutating func refresh(_ index: Int) {
        parts[index].pieces = parts[index].pieces.map(current)
    }

    /// Keeps what a helper answered. It also counts for the things that the helper has `changed`, as they are
    /// now, or they would be done again.
    mutating func finish(_ index: Int, with new: [String], changed: Set<String>) throws {
        lines[parts[index].place] = new
        let ids = parts[index].pieces.map { changed.contains($0.thing) ? current($0).id : $0.id }
        let entry = Entry(part: ids.joined(separator: " "), lines: new)
        let earlier = try Self.earlier(in: entries)
        try Vault.write(earlier + Data("\n".utf8) + JSON.encode(entry), to: entries)
        try write(answers)
    }

    func write(_ answers: [String]) throws {
        try Vault.write(Data(answers.map { $0 + "\n" }.joined().utf8), to: file)
    }

    // MARK: - Parts

    /// The same file as it is now. One that is gone or got long keeps the old text, which nobody can save
    /// over the new one.
    private func current(_ piece: Piece) -> Piece {
        guard piece.known?.missing.isEmpty == true else { return piece }
        let new = Self.pieces(of: piece.thing, in: folder, size: partSize)
        return new.count == 1 && new[0].known != nil ? new[0] : piece
    }

    /// Small text files go together, long ones in pieces. Of anything else, each is a part of its own.
    private static func parts(of pieces: [(place: Int, piece: Piece)], size: Int) -> [Part] {
        var parts: [Part] = []
        // Files next to each other often belong together, so only a few groups wait for more.
        var groups: [Part] = []
        for (place, piece) in pieces {
            let room = size - piece.text.utf8.count
            if piece.known == nil {
                parts.append(Part(pieces: [piece], place: place))
            } else if let index = groups.firstIndex(where: { $0.text.utf8.count <= room }) {
                groups[index].pieces.append(piece)
            } else {
                groups.append(Part(pieces: [piece], place: place))
            }
            if groups.count > 8 { parts.append(groups.removeFirst()) }
        }
        return parts + groups
    }

    private static func pieces(of thing: String, in folder: URL, size: Int) -> [Piece] {
        guard let text = text(of: thing, in: folder) else {
            return [Piece(thing: thing, name: thing, text: thing, known: nil)]
        }
        let lines = text.lines.enumerated().map { "\($0 + 1)\t\($1.prefix(size))" }
        let slices = slices(of: lines, size: size)
        return slices.map { slice in
            let range = "lines \(slice.startIndex + 1) to \(slice.endIndex) of \(lines.count)"
            let name = slices.count == 1 ? thing : "\(thing), \(range)"
            var missing = IndexSet(lines.indices)
            missing.remove(integersIn: slice.startIndex..<slice.endIndex)
            return Piece(
                thing: thing, name: name,
                text: "\(name), with a number before each line:\n\(slice.joined(separator: "\n"))\n\n",
                known: Known(text, missing: missing))
        }
    }

    /// Nil when it isn't the path of a file with plain text.
    private static func text(of thing: String, in folder: URL) -> String? {
        let file = URL(filePath: (thing as NSString).expandingTildeInPath, relativeTo: folder)
        if let conversation = try? Session.text(in: file) { return conversation }
        let size = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard file.isFile, size ?? 0 < 10_000_000, let data = try? Vault.data(of: file) else { return nil }
        return try? Document.editable(data, of: file).text
    }

    private static func slices(of lines: [String], size: Int) -> [ArraySlice<String>] {
        var slices: [ArraySlice<String>] = []
        var start = 0
        while start < lines.count {
            var end = start
            var length = 0
            while end < lines.count, end == start || length + lines[end].utf8.count < size {
                length += lines[end].utf8.count + 1
                end += 1
            }
            // An empty line is mostly between two functions, where a cut does the least harm.
            if end < lines.count, let gap = lines[start..<end].lastIndex(where: { $0.last == "\t" }),
                gap > (start + end) / 2 {
                end = gap + 1
            }
            slices.append(lines[start..<end])
            start = end
        }
        return slices
    }
}
