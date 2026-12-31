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
    static let link = Style(rawValue: 1 << 9)
    /// The backgrounds of what a change brings and takes.
    static let added = Style(rawValue: 1 << 10)
    static let removed = Style(rawValue: 1 << 11)
    // The parts of code.
    static let keyword = Style(rawValue: 1 << 12)
    static let string = Style(rawValue: 1 << 13)
    static let number = Style(rawValue: 1 << 14)
    static let comment = Style(rawValue: 1 << 15)
    static let type = Style(rawValue: 1 << 16)
    /// The name of a function that is called, of a command or of a value.
    static let call = Style(rawValue: 1 << 17)
    /// Attributes, macros and the variables of a shell.
    static let mark = Style(rawValue: 1 << 18)

    // Colors that can be read on a light background and on a dark one.
    private static let colors: [(Style, String)] = [
        (.bold, "1"), (.dim, "2"), (.red, "38;5;196"), (.green, "38;5;28"), (.yellow, "38;5;136"),
        (.code, "38;5;134"), (.accent, "38;5;166"), (.keyword, "38;5;168"), (.string, "38;5;64"),
        (.number, "38;5;136"), (.comment, "38;5;244"), (.type, "38;5;30"), (.call, "38;5;68"),
        (.mark, "38;5;134"), (.link, "4;38;5;33"), (.selected, "7"),
    ]
    // They come first, so that the colors after them replace their own.
    private static let darkBands: [(Style, String)] = [
        (.band, "38;5;255;48;5;236"), (.added, "38;5;255;48;2;16;42;26"),
        (.removed, "38;5;255;48;2;58;22;26"),
    ]
    private static let lightBands: [(Style, String)] = [
        (.band, "48;5;255"), (.added, "48;2;224;245;228"), (.removed, "48;2;253;230;230"),
    ]

    /// Whether the terminal has a light background, as far as it has told.
    @MainActor static var isOnLight = false

    /// Switches the terminal to this style, whatever it had before.
    @MainActor var escape: String {
        var text = "\u{1B}[0"
        for (style, code) in (Self.isOnLight ? Self.lightBands : Self.darkBands) + Self.colors
        where contains(style) {
            text += ";\(code)"
        }
        return text + "m"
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

    /// With the addresses of web pages in it marked as links.
    var linked: [Cell] {
        let text = string
        // Characters can melt together in a text, and then the places wouldn't fit.
        guard text.contains("://"), text.count == count else { return self }
        var cells = self
        // The mark at the end of a sentence isn't part of it, and a bracket only when it was opened there.
        for match in text.matches(
            of: #/https?://(?:[^\s()<>"'`]|\([^\s()<>"'`]*\))*(?:[^\s()<>"'`.,;:!?*\]]|\([^\s()<>"'`]*\))/#)
        {
            let start = text.distance(from: text.startIndex, to: match.range.lowerBound)
            for place in start..<start + match.output.count {
                cells[place].style = cells[place].style.intersection(.band).union(.link)
            }
        }
        return cells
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
    /// What the user writes, with its links. In each line, what stands between backticks is colored along
    /// with them.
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
        return cells.linked
    }
}

struct Row {
    var cells: [Cell]
    /// What stood where the row was broken off from the one before it.
    var joint = "\n"
    /// Whether a message of the user begins here.
    var isHeading = false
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
    /// A background that goes from edge to edge.
    var band: Style = []
    /// Whether a message of the user begins with it, which stays in view while what came of it goes by.
    var isHeading = false
    /// What a click on the line shows below it, or hides again.
    var details: [Line] = []
    var isOpen = false
    /// All that a command wrote, and how many lines of it aren't blank. `details` has only the end of it
    /// until a click, because the cells of all of it take many times the memory.
    var output: (text: String, count: Int)?

    func rows(in width: Int) -> [Row] {
        guard output != nil else {
            return ownRows(in: width) + (isOpen ? details.flatMap { $0.rows(in: width) } : [])
        }
        if isOpen { return details.flatMap { $0.rows(in: width) } + [Row(cells: Self.sign("− show less"))] }
        let hidden = hiddenCount(in: width)
        return details.map { $0.row(cutTo: width) } + (hidden > 0 ? [Row(cells: Self.more(hidden))] : [])
    }

    /// The line after a click on it. Nil when it has nothing more to show.
    func toggled(in width: Int) -> Line? {
        if let output {
            return isOpen || hiddenCount(in: width) > 0 ? Line.output(output.text, isOpen: !isOpen) : nil
        }
        return details.isEmpty ? nil : Line.thought(text.string, details, isOpen: !isOpen)
    }

    /// For a terminal without a window, where nothing can be opened.
    var plainRows: [[Cell]] {
        guard let output else { return [lead + text] }
        let hidden = output.count - details.count
        return details.map { $0.lead + $0.text } + (hidden > 0 ? [Self.more(hidden)] : [])
    }

    /// How many lines of the output can't be seen as a whole while it is closed.
    private func hiddenCount(in width: Int) -> Int {
        (output?.count ?? 0) - details.count { $0.lead.width + $0.text.width <= width }
    }

    /// All of it in one row, so that columns stay below each other.
    private func row(cutTo width: Int) -> Row {
        let cells = lead + text
        return Row(cells: cells.width <= width ? cells : cells.cut(to: width - 1) + [Cell("…", .dim)])
    }

    private static func more(_ count: Int) -> [Cell] { sign("+ \(count) \(count == 1 ? "line" : "lines")") }

    private static func sign(_ text: String) -> [Cell] { [Cell]("     \(text)", .dim) }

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
        rows[0].isHeading = isHeading
        guard !band.isEmpty else { return rows }
        return rows.map { row in
            var row = row
            row.cells = row.cells.padded(to: width).map { Cell($0.character, $0.style.union(band)) }
            return row
        }
    }
}

extension Line {
    /// What the user asked for, or only their answer to a question about it.
    static func request(_ text: String, isAnswer: Bool = false) -> [Line] {
        parts(of: text).enumerated().map { index, part in
            let cells = Array(part.replacing("\t", with: "    ")).cells
            return Line(
                source: .user, lead: [Cell](index == 0 ? " › " : "   ", .accent), text: cells, indent: 3,
                band: .band, isHeading: index == 0 && !isAnswer)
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
    @MainActor static func step(_ action: String, _ object: String) -> [Line] {
        var shell = Syntax("sh")
        return parts(of: object).enumerated().map { index, part in
            let text = (action == "$" ? shell.cells(of: part) : [Cell](part)).linked
            return index == 0
                ? Line(
                    source: .tools, lead: [Cell]("● ", .green),
                    text: [Cell](action, .bold) + [Cell](" ") + text, indent: 4)
                : Line(source: .tools, lead: [Cell]("  "), text: text, indent: 4)
        }
    }

    /// What came of a step.
    static func result(_ text: String, _ style: Style = .dim) -> [Line] {
        parts(of: text).enumerated().map { index, part in
            let lead = [Cell](index == 0 ? "  ⎿  " : "     ", .dim)
            return Line(source: .tools, lead: lead, text: [Cell](part, style).linked, indent: 5)
        }
    }

    /// What a command wrote. Closed, it shows the last three lines that aren't blank.
    static func output(_ text: String, isOpen: Bool = false) -> Line {
        let lines = parts(of: text).filter { !$0.allSatisfy(\.isWhitespace) }
        return Line(
            source: .tools, details: result(isOpen ? text : lines.suffix(3).joined(separator: "\n")),
            isOpen: isOpen, output: (text, lines.count))
    }

    /// What loom itself has to say.
    static func note(_ text: String, _ style: Style = .dim) -> [Line] {
        parts(of: text).map {
            Line(source: .loom, lead: [Cell]("  "), text: [Cell]($0, style).linked, indent: 2)
        }
    }

    /// A line of what the model says, without the marks of Markdown.
    static func reply(_ text: String, isFirst: Bool) -> Line {
        let lead = lead(isFirst)
        if let mark = text.prefixMatch(of: #/#{1,6} +/#) {
            let heading = [Cell](text[mark.range.upperBound...], [.bold, .accent])
            return Line(source: .model, lead: lead, text: heading, indent: 2)
        }
        let bullet = text.prefixMatch(of: #/ *(?:[-*•]|\d+[.)]) +/#)?.output ?? text.prefix(0)
        var cells = [Cell](bullet, .accent)
        var place = bullet.endIndex
        let marks = #/
            \*\*(?<bold>.+?)\*\* | `(?<code>[^`]+)` | \[(?<name>[^\[\]]+)\]\((?<address>https?:[^\s\(\)]+)\)
            /#
        for match in text[place...].matches(of: marks) {
            cells += [Cell](text[place..<match.range.lowerBound])
            if let bold = match.bold {
                cells += [Cell](bold, .bold)
            } else if let code = match.code {
                cells += [Cell](code, .code)
            } else if let name = match.name, let address = match.address {
                cells += [Cell](name == address ? address : "\(name) (\(address))")
            }
            place = match.range.upperBound
        }
        cells += [Cell](text[place...])
        let start = bullet.isEmpty ? text.prefix { $0 == " " }.count : bullet.count
        return Line(source: .model, lead: lead, text: cells.linked, indent: 2 + start)
    }

    /// A line of code in what the model says.
    static func code(_ cells: [Cell], isFirst: Bool) -> Line {
        let start = cells.prefix(while: \.isSpace).count
        return Line(source: .model, lead: lead(isFirst), text: cells.linked, indent: start + 2)
    }

    private static func lead(_ isFirst: Bool) -> [Cell] { [Cell](isFirst ? "● " : "  ", .accent) }

    private static func parts(of text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }
}
