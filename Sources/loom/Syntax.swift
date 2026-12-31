import Foundation
import JavaScriptCore
import MachO

/// Colors code line by line, with highlight.js, which the executable carries inside itself.
@MainActor
struct Syntax {
    private static let shells: Set = ["sh", "bash", "zsh", "shell", "console", "terminal"]
    /// The endings of files that highlight.js has no name for.
    private static let endings = ["entitlements": "xml", "jsonl": "json", "m": "objectivec", "metal": "cpp"]
    /// Characters of lines that are read again for the next one, in at most 45 ms.
    private static let openLimit = 10_000
    /// So many characters take at most 13 ms. The model writes a piece of a line in 20, and some files have
    /// all they hold in a single one.
    private static let quickLimit = 2000
    /// Takes code and the name of a language, and returns HTML, or null if it doesn't know the language.
    private static let highlight: JSValue? = {
        var size: UInt = 0
        let header = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        guard let bytes = getsectiondata(header, "__TEXT", "__highlight", &size), let context = JSContext()
        else { return nil }
        let script = UnsafeBufferPointer(start: bytes, count: Int(size))
        context.evaluateScript(String(decoding: script, as: UTF8.self))
        return context.evaluateScript(
            """
            (code, language) => hljs.getLanguage(language)
                ? hljs.highlight(code, { language, ignoreIllegals: true }).value : null
            """)
    }()

    private let language: String
    /// How code looks in a language that isn't known.
    private let plain: Style
    private var commands: Commands?
    /// The lines since a comment, a text or the like began that hasn't ended yet. highlight.js reads only
    /// whole texts, and with all of the lines before it a long one would take ever longer.
    private var open = ""

    /// `name` is what stands after ``` in Markdown, or the ending of a file.
    init(_ name: String, orElse plain: Style = .code) {
        let name = name.lowercased()
        language = Self.endings[name] ?? name
        commands = Self.shells.contains(name) ? Commands() : nil
        self.plain = plain
    }

    /// The next line. Lines have to come in order, because a comment may go on.
    mutating func cells(of line: some StringProtocol) -> [Cell] {
        // The first half of a line break from Windows, which Swift would take for one with the second.
        let line = String(line).replacing("\r", with: " ")
        if let cells = commands?.cells(of: line) { return cells }
        let code = "\(open)\(line)\n"
        guard line.utf8.count <= Self.quickLimit,
            let html = Self.highlight?.call(withArguments: [code, language]), html.isString
        else {
            open = ""
            return [Cell](line, plain)
        }
        // The lines before this one, which only tell how it begins.
        var linesBefore = open.utf8.count { $0 == UInt8(ascii: "\n") }
        // For each scalar of the line. An accent or the end of an emoji can stand right after a tag, and
        // Swift takes that for one character with it.
        var colors: [Style] = []
        // Each part of the code is in a span, which can have others in it.
        var styles: [Style] = []
        var isOpen = false
        let pieces = #/<span class="([^"]*)">|(<\/span>)|(\n)|&[^;]*;|[^<&\n]+/#
        for piece in html.toString().matches(of: pieces.matchingSemantics(.unicodeScalar)) {
            if let kind = piece.1 {
                styles.append(Self.style(of: String(kind)) ?? styles.last ?? [])
            } else if piece.2 != nil {
                _ = styles.popLast()
            } else if piece.3 != nil {
                (linesBefore, isOpen) = (linesBefore - 1, !styles.isEmpty)
            } else if linesBefore == 0 {
                // An & begins the name of a single mark, such as &lt;.
                let count = piece.0.first == "&" ? 1 : piece.0.unicodeScalars.count
                colors += [Style](repeating: styles.last ?? [], count: count)
            }
        }
        open = isOpen && code.utf8.count < Self.openLimit ? code : ""
        var place = 0
        return line.flatMap { character in
            defer { place += character.unicodeScalars.count }
            return [Cell]("\(character)", colors.indices.contains(place) ? colors[place] : plain)
        }
    }

    /// A line that isn't finished yet. It gets its colors only at its end when they would take too long.
    func cells(ofUnfinished line: String) -> [Cell] {
        guard open.utf8.count + line.utf8.count <= Self.quickLimit else { return [Cell](line, plain) }
        var copy = self
        return copy.cells(of: line)
    }

    /// Nil for a part that looks like what is around it.
    private static func style(of kind: String) -> Style? {
        switch kind.replacing("hljs-", with: "") {
        case "keyword", "literal", "name", "selector-tag", "variable language_": .keyword
        case "string", "regexp", "char escape_": .string
        case "number": .number
        case "comment", "quote", "doctag": .comment
        case "type", "title class_", "title class_ inherited__", "attr", "attribute", "selector-class",
            "selector-id":
            .type
        case "title", "title function_", "title function_ invoke__", "built_in": .call
        case "meta", "symbol", "variable", "variable constant_", "template-variable", "selector-pseudo": .mark
        case "code": .code
        case "link": .link
        case "bullet": .accent
        case "section": [.bold, .accent]
        case "strong": .bold
        case "addition": .green
        case "deletion": .red
        // Code that is put into a text.
        case "subst": []
        default: nil
        }
    }
}

/// Colors commands for a shell. highlight.js leaves most of their words as they are.
private struct Commands {
    private static let keywords: Set = [
        "!", "case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in",
        "local", "return", "select", "sudo", "then", "time", "until", "while", "{", "}",
    ]
    /// After these comes a name, and after the others another command.
    private static let naming: Set = ["case", "export", "for", "function", "local", "select"]
    private static let marks: Set<Character> = [
        " ", ";", "|", "&", "(", ")", "<", ">", "\"", "'", "`", "$",
    ]

    /// What the text ends with that hasn't ended yet.
    private var quote: Character?
    /// Whether the next word is a command.
    private var isCommand = true

    mutating func cells(of line: some StringProtocol) -> [Cell] {
        var cells = [Cell](line)
        let text = cells.map(\.character)
        var place = 0
        while place < text.count {
            let start = place
            let style = next(in: text, at: &place)
            // A backslash at the end has nothing after it.
            place = min(place, text.count)
            for index in start..<place { cells[index].style = style }
        }
        if text.last != "\\" { isCommand = true }
        return cells
    }

    /// Moves `place` behind the next piece of the line, and returns how that looks.
    private mutating func next(in text: [Character], at place: inout Int) -> Style {
        let start = place
        if let quote {
            while place < text.count, text[place] != quote {
                place += text[place] == "\\" && quote == "\"" ? 2 : 1
            }
            if place < text.count { self.quote = nil }
            place += 1
            return .string
        }
        let first = text[place]
        let before = place > 0 ? text[place - 1] : " "
        let after = place + 1 < text.count ? text[place + 1] : " "
        switch first {
        case "\"", "'":
            (quote, isCommand) = (first, false)
            place += 1
            return .string
        case "#" where before == " ":
            place = text.count
            return .comment
        case "$" where after != "(" && after != " ":
            isCommand = false
            place += 2
            if after == "{" {
                while place < text.count, text[place - 1] != "}" { place += 1 }
            } else if after.isLetter || after == "_" {
                while place < text.count, text[place].isLetter || text[place].isNumber || text[place] == "_" {
                    place += 1
                }
            }
            return .mark
        case _ where Self.marks.contains(first):
            place += 1
            // In 2>&1 no other command begins.
            if ";|&(`".contains(first), before != ">" { isCommand = true }
            return []
        default:
            while place < text.count, !Self.marks.contains(text[place]) {
                place += text[place] == "\\" ? 2 : 1
            }
            let word = String(text[start..<min(place, text.count)])
            guard isCommand else { return word.hasPrefix("-") ? .type : [] }
            if Self.keywords.contains(word) {
                isCommand = !Self.naming.contains(word)
                return .keyword
            }
            if word.contains(#/^\w+=/#) { return .mark }
            isCommand = false
            return .call
        }
    }
}
