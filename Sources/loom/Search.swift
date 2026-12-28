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
    private static let sizeLimit = 10_000_000
    /// So much of a line is shown. In a longer one, such as a whole conversation, that is around the match.
    private static let width = 300

    let root: URL

    /// The files whose path, or whose name if `pattern` has no slash, fits the pattern.
    @concurrent func files(like pattern: String) async throws -> [String] {
        try files(fitting: pattern)
    }

    private func files(fitting pattern: String) throws -> [String] {
        let expression = try Self.expression(for: pattern)
        return try files().filter { Self.matches(expression, pattern.contains("/") ? $0 : Self.name(of: $0)) }
    }

    /// The lines that `pattern` is found in, an expression or, if it is none, plain text. `include` is a
    /// pattern for the files.
    @concurrent func lines(with pattern: String, include: String?) async throws -> [Match] {
        let expression =
            try (try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines))
            ?? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: pattern))
        let files = try !root.isFolder ? [""] : include.map(files(fitting:)) ?? files()
        return try files.flatMap { file in
            try Task.checkCancellation()
            return Self.matches(of: expression, in: file.isEmpty ? root : root.appending(path: file)).map {
                Match(file: file, line: $0, text: $1)
            }
        }
    }

    private static func matches(of expression: NSRegularExpression, in file: URL) -> [(Int, String)] {
        let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size ?? 0 < sizeLimit, let data = try? Data(contentsOf: file, options: .mappedIfSafe),
            !data.prefix(8192).contains(0)
        else { return [] }
        let text = String(decoding: data, as: UTF8.self) as NSString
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

    /// All files below `root` that nothing hides, relative to it.
    private func files() throws -> [String] {
        var files: [String] = []
        try collect(in: "", rules: [], into: &files)
        return files
    }

    private func collect(in folder: String, rules: [Rule], into files: inout [String]) throws {
        try Task.checkCancellation()
        // What is in a folder that is a link can only be listed at its real place.
        let place = folder.isEmpty ? root.resolvingSymlinksInPath() : root.appending(path: folder)
        let rules = try rules + Self.rules(in: place, called: folder)
        let items = try FileManager.default.contentsOfDirectory(
            at: place, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: .skipsHiddenFiles)
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isFolder = values.isDirectory == true && values.isSymbolicLink != true
            let path = folder.isEmpty ? item.lastPathComponent : "\(folder)/\(item.lastPathComponent)"
            if item.lastPathComponent == "node_modules" || Self.hides(rules, path, isFolder) { continue }
            if !isFolder {
                files.append(path)
            } else if FileManager.default.isReadableFile(atPath: item.path) {
                try collect(in: path, rules: rules, into: &files)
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
