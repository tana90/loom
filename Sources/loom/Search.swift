import Foundation

/// Finds files by their names and text in them, as opencode's glob and grep do. No command has to be judged
/// for that, and what .gitignore names stays out.
struct Search: Sendable {
    struct Match: Sendable {
        /// Relative to `root`.
        let file: String
        let line: Int
        let text: String
    }

    /// A line of a .gitignore.
    private struct Rule {
        /// The folder of that .gitignore, relative to `root`.
        let place: String
        let pattern: NSRegularExpression
        let isForFolders: Bool
        let isException: Bool
    }

    /// A larger file is no text that somebody wrote.
    static let sizeLimit = 10_000_000
    /// So much of a line is shown. In a longer one, such as a whole conversation, that is around the match.
    private static let width = 300

    let root: URL

    /// The files and folders whose path, or whose name if `pattern` has no slash, fits the pattern. Folders
    /// have a slash at the end.
    @concurrent func paths(like pattern: String) async throws -> [String] {
        try paths(fitting: pattern)
    }

    private func paths(fitting pattern: String) throws -> [String] {
        let pattern = Self.plain(pattern)
        let expression = try Self.expression(for: pattern)
        return try paths().filter { path in
            let path = Self.plain(path)
            return Self.matches(expression, pattern.contains("/") ? path : Self.name(of: path))
        }
    }

    /// Without the slash of a folder, and without regard to capitals and accents, as the Finder searches. Mac
    /// programs also write accents apart from their letters, so that not even the exact name would fit.
    private static func plain(_ path: String) -> String {
        (path.hasSuffix("/") ? String(path.dropLast()) : path)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// The lines that `pattern` is found in, an expression or, if it is none, plain text. `include` is a
    /// pattern for the files.
    @concurrent func lines(
        with pattern: String, include: String?, ignoringCase: Bool = false
    ) async throws -> [Match] {
        guard root.exists || Session.isOne(root) else {
            throw CommandError("there is no file or folder \(root.path)")
        }
        let options: NSRegularExpression.Options =
            ignoringCase ? [.anchorsMatchLines, .caseInsensitive] : .anchorsMatchLines
        let expression =
            try (try? NSRegularExpression(pattern: pattern, options: options))
            ?? NSRegularExpression(
                pattern: NSRegularExpression.escapedPattern(for: pattern), options: options)
        let files = try !root.isFolder ? [""] : include.map(paths(fitting:)) ?? paths()
        var matches: [Match] = []
        for file in files where !file.hasSuffix("/") {
            try Task.checkCancellation()
            guard let text = Self.text(of: file.isEmpty ? root : root.appending(path: file)) else {
                if !file.isEmpty { continue }
                throw CommandError(
                    "it isn't plain text, or it has more than \(Self.sizeLimit / 1_000_000) MB; "
                        + "use read_file, or a command such as grep")
            }
            matches += Self.matches(of: expression, in: text).map { Match(file: file, line: $0, text: $1) }
        }
        return matches
    }

    /// Nil when that is no plain text, or too much of it.
    private static func text(of file: URL) -> String? {
        // Without what loom and its tools have put into a conversation.
        if let text = try? Session.text(in: file) { return text }
        let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size ?? 0 < sizeLimit, let data = try? Vault.data(of: file, options: .mappedIfSafe),
            !data.prefix(8192).contains(0)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func matches(of expression: NSRegularExpression, in text: String) -> [(Int, String)] {
        let text = text as NSString
        var found: [(Int, String)] = []
        var (line, start) = (1, 0)
        expression.enumerateMatches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            match, _, _ in
            guard let place = match?.range.location else { return }
            var range = text.lineRange(for: NSRange(location: start, length: 0))
            while NSMaxRange(range) <= place, NSMaxRange(range) < text.length {
                line += 1
                range = text.lineRange(for: NSRange(location: NSMaxRange(range), length: 0))
            }
            start = range.location
            if found.last?.0 == line { return }
            let isLong = range.length > width
            let begin = isLong ? max(range.location, place - width / 3) : range.location
            let part = NSRange(location: begin, length: min(NSMaxRange(range) - begin, width))
            let shown = text.substring(with: text.rangeOfComposedCharacterSequences(for: part))
            let lead = begin > range.location ? "…" : ""
            found.append((line, lead + shown.trimmingCharacters(in: .newlines)))
        }
        return found
    }

    // MARK: - Files

    /// All files and folders below `root` that nothing hides, relative to it.
    private func paths() throws -> [String] {
        var paths: [String] = []
        try collect(in: "", rules: [], into: &paths)
        return paths
    }

    private func collect(in folder: String, rules: [Rule], into paths: inout [String]) throws {
        try Task.checkCancellation()
        // What is in a folder that is a link can only be listed at its real place.
        let place = folder.isEmpty ? root.resolvingSymlinksInPath() : root.appending(path: folder)
        // Who only comes by there, on the way through a larger folder, can do without them.
        if let names = try folder.isEmpty ? Session.listing(of: place) : try? Session.listing(of: place) {
            paths += names.map { folder.isEmpty ? $0 : "\(folder)/\($0)" }
            return
        }
        let rules = try rules + Self.rules(in: place, called: folder)
        let items = try FileManager.default.contentsOfDirectory(
            at: place, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: .skipsHiddenFiles)
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isFolder = values.isDirectory == true && values.isSymbolicLink != true
            let path = folder.isEmpty ? item.lastPathComponent : "\(folder)/\(item.lastPathComponent)"
            if item.lastPathComponent == "node_modules" || Self.hides(rules, path, isFolder) { continue }
            paths.append(isFolder ? "\(path)/" : path)
            if isFolder, FileManager.default.isReadableFile(atPath: item.path) {
                try collect(in: path, rules: rules, into: &paths)
            }
        }
    }

    private static func rules(in folder: URL, called place: String) throws -> [Rule] {
        // Most folders have none.
        let file = folder.appending(path: ".gitignore")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return try text.split(whereSeparator: \.isNewline).compactMap { line in
            var pattern = line.trimmingCharacters(in: .whitespaces)
            guard !pattern.isEmpty, !pattern.hasPrefix("#") else { return nil }
            let isException = pattern.hasPrefix("!")
            if isException { pattern.removeFirst() }
            let isForFolders = pattern.hasSuffix("/")
            if isForFolders { pattern.removeLast() }
            // With a slash in it, a pattern counts from the folder of the .gitignore.
            let isAnchored = pattern.contains("/")
            return Rule(
                place: place, pattern: try expression(for: isAnchored ? pattern : "**/\(pattern)"),
                isForFolders: isForFolders, isException: isException)
        }
    }

    /// Of all rules that fit, the last one counts.
    private static func hides(_ rules: [Rule], _ path: String, _ isFolder: Bool) -> Bool {
        let last = rules.last { rule in
            let start = rule.place.isEmpty ? "" : "\(rule.place)/"
            let name = String(path.dropFirst(start.count))
            return (isFolder || !rule.isForFolders) && matches(rule.pattern, name)
        }
        return last?.isException == false
    }

    private static func name(of path: String) -> String { (path as NSString).lastPathComponent }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// A pattern such as src/**/*.{ts,tsx} as an expression.
    private static func expression(for pattern: String) throws -> NSRegularExpression {
        var (text, isInBraces) = ("", false)
        var rest = pattern[...]
        for start in ["./", "/"] where rest.hasPrefix(start) { rest = rest.dropFirst(start.count) }
        while let character = rest.first {
            if rest.hasPrefix("**/") {
                (text, rest) = (text + "(?:.*/)?", rest.dropFirst(3))
            } else if rest.hasPrefix("**") {
                (text, rest) = (text + ".*", rest.dropFirst(2))
            } else {
                rest.removeFirst()
                switch character {
                case "*": text += "[^/]*"
                case "?": text += "[^/]"
                case "[", "]": text.append(character)
                case "{": (text, isInBraces) = (text + "(?:", true)
                case "}" where isInBraces: (text, isInBraces) = (text + ")", false)
                case "," where isInBraces: text += "|"
                default: text += NSRegularExpression.escapedPattern(for: String(character))
                }
            }
        }
        return try NSRegularExpression(pattern: "^\(text)$")
    }
}
