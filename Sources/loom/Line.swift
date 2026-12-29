import Foundation

/// How a character looks.
struct Style: OptionSet {
    let rawValue: Int

    static let bold = Style(rawValue: 1 << 0)
    static let dim = Style(rawValue: 1 << 1)
    static let red = Style(rawValue: 1 << 2)
    static let green = Style(rawValue: 1 << 3)
    static let yellow = Style(rawValue: 1 << 4)
    static let code = Style(rawValue: 1 << 5)
    static let accent = Style(rawValue: 1 << 6)
    /// The background of what the user wrote.
    static let band = Style(rawValue: 1 << 7)
    static let selected = Style(rawValue: 1 << 8)

    /// Whether the terminal has a light background, as far as it has told.
    @MainActor static var isOnLight = false

    /// Switches the terminal to this style, whatever it had before.
    @MainActor var escape: String {
        // Colors that can be read on a light background and on a dark one.
        // The band comes first, so that the colors after it replace its own.
        let codes: [(Style, String)] = [
            (.band, Self.isOnLight ? "48;5;255" : "38;5;255;48;5;236"), (.bold, "1"), (.dim, "2"),
            (.red, "38;5;196"), (.green, "38;5;28"), (.yellow, "38;5;136"), (.code, "38;5;32"),
            (.accent, "38;5;166"), (.selected, "7"),
        ]
        return "\u{1B}[0" + codes.filter { contains($0.0) }.map { ";\($0.1)" }.joined() + "m"
    }
}

/// A character in the terminal.
struct Cell {
    let character: Character
    var style: Style
    /// The columns it takes.
    let width: Int

    init(_ character: Character, _ style: Style = []) {
        let scalars = character.unicodeScalars
        // What steers the terminal must not get there.
        let isControl = scalars.contains { $0.properties.generalCategory == .control }
        self.character = isControl ? " " : character
        self.style = style
        if character.isASCII || isControl {
            width = 1
        } else if scalars.contains(where: { $0 == "\u{FE0F}" || ("\u{1F1E6}"..."\u{1F1FF}").contains($0) }) {
            // Symbols shown as pictures, and flags.
            width = 2
        } else {
            let columns = scalars.map { wcwidth(wchar_t(bitPattern: $0.value)) }.max() ?? 1
            width = columns < 0 ? 1 : Int(columns)
        }
    }

    var isSpace: Bool { character == " " }
}

extension [Cell] {
    init(_ text: some StringProtocol, _ style: Style = []) {
        self = text.flatMap { $0 == "\t" ? "    " : "\($0)" }.map { Cell($0, style) }
    }

    var string: String { String(map(\.character)) }

    /// The columns it takes.
    var width: Int { reduce(0) { $0 + $1.width } }

    /// For the terminal, with what sets the styles.
    @MainActor var escaped: String {
        var text = ""
        var style: Style = []
        for cell in self {
            if cell.style != style { text += cell.style.escape }
            style = cell.style
            text.append(cell.character)
        }
        return style.isEmpty ? text : text + Style().escape
    }

    /// As much of it as `width` columns hold.
    func cut(to width: Int) -> [Cell] {
        var left = width
        return Array(
            prefix {
                left -= $0.width
                return left >= 0
            })
    }

    func padded(to width: Int) -> [Cell] {
        self + [Cell](repeating: Cell(" "), count: Swift.max(width - self.width, 0))
    }
}

extension [Character] {
    /// What the user writes. In each line, what stands between backticks is colored along with them.
    var cells: [Cell] {
        var cells = map { Cell($0) }
        var start: Int?
        for (index, character) in enumerated() {
            if character.isNewline { start = nil }
            guard character == "`" else { continue }
            if let first = start, index > first + 1 {
                for place in first...index { cells[place].style = .code }
                start = nil
            } else {
                start = index
            }
        }
        return cells
    }
}

struct Row {
    var cells: [Cell]
    /// What stood where the row was broken off from the one before it.
    var joint = "\n"
}

/// A line of the conversation. It is shown in as many rows as it needs.
struct Line {
    /// Whom it comes from. A blank row keeps apart what comes from different ones.
    enum Source { case user, thought, model, tools, loom }

    let source: Source
    /// What the first row begins with.
    var lead: [Cell] = []
    var text: [Cell] = []
    /// By how much the other rows are indented.
    var indent = 0
    /// What a click on the line shows below it, or hides again.
    var details: [Line] = []
    var isOpen = false

    func rows(in width: Int) -> [Row] {
        ownRows(in: width) + (isOpen ? details.flatMap { $0.rows(in: width) } : [])
    }

    private func ownRows(in width: Int) -> [Row] {
        let indentation = [Cell](String(repeating: " ", count: min(indent, width / 2)))
        var rows: [Row] = []
        var row = Row(cells: lead)
        var used = lead.width
        /// Where the text of the row begins, and its last word.
        var start = lead.count
        var word: Int?
        for cell in text {
            if used + cell.width > width {
                let moved = cell.isSpace ? [] : row.cells[(word ?? row.cells.count)...]
                let isInWord = !cell.isSpace && word == nil
                row.cells.removeLast(moved.count)
                rows.append(row)
                row = Row(cells: indentation + moved, joint: isInWord ? "" : " ")
                used = row.cells.width
                start = indentation.count
                word = nil
            }
            // The break takes the place of the spaces.
            if cell.isSpace, !rows.isEmpty, row.cells.count == start { continue }
            row.cells.append(cell)
            used += cell.width
            if cell.isSpace, row.cells[start...].contains(where: { !$0.isSpace }) { word = row.cells.count }
        }
        rows.append(row)
        guard source == .user, !lead.isEmpty else { return rows }
        return rows.map { row in
            let band = row.cells.padded(to: width).map { Cell($0.character, $0.style.union(.band)) }
            return Row(cells: band, joint: row.joint)
        }
    }
}

extension Line {
    /// What the user asked for.
    static func request(_ text: String) -> [Line] {
        parts(of: text).enumerated().map { index, part in
            let cells = Array(part.replacing("\t", with: "    ")).cells
            return Line(source: .user, lead: [Cell](index == 0 ? " › " : "   "), text: cells, indent: 3)
        }
    }

    /// Stands for what the model thinks, which is in `details`.
    static func thought(_ title: String, _ details: [Line] = [], isOpen: Bool = false) -> Line {
        Line(
            source: .thought, lead: [Cell](isOpen ? "▾ " : "▸ ", .dim), text: [Cell](title, .dim),
            indent: 2, details: details, isOpen: isOpen)
    }

    /// Stands for a text, which a click on it shows.
    static func folded(_ title: String, _ text: String) -> Line {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        return thought(
            title,
            parts.map { Line(source: .thought, lead: [Cell]("  "), text: [Cell]($0, .dim), indent: 2) })
    }

    /// Something that the agent does.
    static func step(_ action: String, _ object: String) -> [Line] {
        parts(of: object).enumerated().map { index, part in
            index == 0
                ? Line(
                    source: .tools, lead: [Cell]("● ", .green),
                    text: [Cell](action, .bold) + [Cell](" \(part)"), indent: 4)
                : Line(source: .tools, lead: [Cell]("  "), text: [Cell](part), indent: 4)
        }
    }

    /// What came of a step.
    static func result(_ text: String, _ style: Style = .dim) -> [Line] {
        parts(of: text).enumerated().map { index, part in
            let lead = [Cell](index == 0 ? "  ⎿  " : "     ", .dim)
            return Line(source: .tools, lead: lead, text: [Cell](part, style), indent: 5)
        }
    }

    /// What loom itself has to say.
    static func note(_ text: String, _ style: Style = .dim) -> [Line] {
        parts(of: text).map { Line(source: .loom, lead: [Cell]("  "), text: [Cell]($0, style), indent: 2) }
    }

    /// A line of what the model says, without the marks of Markdown.
    static func reply(_ text: String, isFirst: Bool, isCode: Bool) -> Line {
        let lead = [Cell](isFirst ? "● " : "  ", .accent)
        let start = text.prefix { $0 == " " }.count
        if isCode { return Line(source: .model, lead: lead, text: [Cell](text, .code), indent: start + 2) }
        if let mark = text.prefixMatch(of: #/#{1,6} +/#) {
            let heading = [Cell](text[mark.range.upperBound...], .bold)
            return Line(source: .model, lead: lead, text: heading, indent: 2)
        }
        var cells: [Cell] = []
        var place = text.startIndex
        for match in text.matches(of: #/\*\*(?<bold>.+?)\*\*|`(?<code>[^`]+)`/#) {
            cells += [Cell](text[place..<match.range.lowerBound])
            cells += match.bold.map { [Cell]($0, .bold) } ?? [Cell](match.code ?? "", .code)
            place = match.range.upperBound
        }
        cells += [Cell](text[place...])
        let bullet = text.prefixMatch(of: #/ *(?:[-*•]|\d+[.)]) +/#)?.output.count
        return Line(source: .model, lead: lead, text: cells, indent: 2 + (bullet ?? start))
    }

    private static func parts(of text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }
}
