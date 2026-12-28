/// The text that the user is writing, and where in it the cursor is.
struct Draft {
    private var text: [Character] = []
    private var cursor = 0

    init(_ text: String = "") {
        insert(text)
    }

    var isEmpty: Bool { text.isEmpty }
    var string: String { String(text) }

    /// What is written of the word at the cursor.
    var word: String {
        let start = text[..<cursor].lastIndex(where: \.isWhitespace).map { $0 + 1 } ?? 0
        return String(text[start..<cursor])
    }

    mutating func insert(_ new: String) {
        text.insert(contentsOf: new, at: cursor)
        cursor += new.count
    }

    /// Puts something else in the place of `word`.
    mutating func replaceWord(with new: String) {
        remove(from: cursor - word.count)
        insert(new)
    }

    /// Carries out a key that moves the cursor or changes the text. Does nothing with others.
    mutating func apply(_ key: Key) {
        switch key {
        case .text(let new): insert(new)
        case .newLine: insert("\n")
        case .left: cursor = max(cursor - 1, 0)
        case .right: cursor = min(cursor + 1, text.count)
        case .wordLeft: cursor = wordStart
        case .wordRight: cursor = wordEnd
        case .lineStart: cursor = lineStart
        case .lineEnd: cursor = lineEnd
        case .backspace: remove(from: max(cursor - 1, 0))
        case .delete, .leave: remove(to: min(cursor + 1, text.count))
        case .deleteWord: remove(from: wordStart)
        case .deleteToStart: remove(from: lineStart)
        case .deleteToEnd: remove(to: lineEnd)
        default: break
        }
    }

    /// Moves the cursor up or down in rows of `width` columns. Returns false when there is no such row.
    mutating func move(rows: Int, in width: Int) -> Bool {
        let places = places(in: width)
        let from = places[cursor]
        let match = places.lastIndex { $0.row == from.row + rows && $0.column <= from.column }
        guard let match else { return false }
        cursor = match
        return true
    }

    /// The rows of `width` columns that the text takes, and where the cursor is in them.
    func rows(in width: Int) -> (rows: [[Cell]], cursor: (row: Int, column: Int)) {
        let places = places(in: width)
        var rows = [[Cell]](repeating: [], count: places[text.count].row + 1)
        for (index, cell) in text.cells.enumerated() where !text[index].isNewline {
            rows[places[index].row].append(cell)
        }
        return (rows, places[cursor])
    }

    /// Where each character goes, and after them the end of the text.
    private func places(in width: Int) -> [(row: Int, column: Int)] {
        var places: [(row: Int, column: Int)] = []
        var (row, column) = (0, 0)
        for character in text {
            let size = Cell(character).width
            if !character.isNewline, column + size > width { (row, column) = (row + 1, 0) }
            places.append((row, column))
            (row, column) = character.isNewline ? (row + 1, 0) : (row, column + size)
        }
        return places + [(row, column)]
    }

    private var lineStart: Int { text[..<cursor].lastIndex(of: "\n").map { $0 + 1 } ?? 0 }
    private var lineEnd: Int { text[cursor...].firstIndex(of: "\n") ?? text.count }

    private var wordStart: Int {
        let end = text[..<cursor].lastIndex { $0.isLetter || $0.isNumber } ?? 0
        return text[..<end].lastIndex { !$0.isLetter && !$0.isNumber }.map { $0 + 1 } ?? 0
    }

    private var wordEnd: Int {
        let start = text[cursor...].firstIndex { $0.isLetter || $0.isNumber } ?? text.count
        return text[start...].firstIndex { !$0.isLetter && !$0.isNumber } ?? text.count
    }

    private mutating func remove(from start: Int) {
        text.removeSubrange(start..<cursor)
        cursor = start
    }

    private mutating func remove(to end: Int) {
        text.removeSubrange(cursor..<end)
    }
}
