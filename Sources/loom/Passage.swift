import Foundation

/// Finds the place that an edit means, also when the model didn't copy it to the letter. Taken over from
/// opencode.
enum Passage {
    /// All places of `passage` in `text`: the exact ones, or else those with other quotes, dashes and spaces,
    /// or else those whose lines only end in other spaces.
    static func places(of passage: String, in text: String) -> [Range<String.Index>] {
        let exact = text.ranges(of: passage)
        if !exact.isEmpty { return exact }
        let indices = Array(text.indices) + [text.endIndex]
        let alike = text.map(plain).ranges(of: passage.map(plain))
        if !alike.isEmpty { return alike.map { indices[$0.lowerBound]..<indices[$0.upperBound] } }

        let lines = text.lineRanges
        let keys = lines.map { key(text[$0]) }
        return keys.ranges(of: passage.lineRanges.map { key(passage[$0]) }).map { found in
            let last = text[lines[found.upperBound - 1]]
            // The line break at the end belongs to it only if the passage has one there too.
            let end = passage.last?.isNewline == true ? last.endIndex : last.trimmed(\.isNewline).endIndex
            return lines[found.lowerBound].lowerBound..<end
        }
    }

    /// For a passage that isn't there: whether `new` already is, or else the lines that come closest, so that
    /// the model needn't read the file again.
    static func hint(for passage: String, new: String, in text: String) -> String? {
        if new.count >= 20, !places(of: new, in: text).isEmpty {
            return "new_string is already in it, so this edit may be done already."
        }
        let originals = text.lineRanges.map { text[$0].trimmed(\.isNewline) }
        let lines = originals.map(words)
        let wanted = passage.lineRanges.map { words(passage[$0]) }
        let places = Dictionary(grouping: lines.indices) { lines[$0] }
        // Every line that is somewhere in the text tells where the passage would begin.
        let telling = wanted.indices.filter { wanted[$0].contains { $0.isLetter || $0.isNumber } }
        let votes = telling.flatMap { index in (places[wanted[index]] ?? []).map { $0 - index } }
        let counts = Dictionary(votes.map { ($0, 1) }, uniquingKeysWith: +)
        guard let (start, count) = counts.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) }),
            count * 2 >= telling.count
        else { return nil }
        let found = wanted.indices.map { $0 + start }
            .filter { lines.indices.contains($0) && lines[$0] == wanted[$0 - start] }
        let shown = (found[0]...found[found.count - 1]).prefix(12)
            .map { "\($0 + 1): \(originals[$0].prefix(200))" }
        return "The closest lines in it:\n\(shown.joined(separator: "\n"))"
    }

    private static func words(_ line: Substring) -> String {
        String(line.map(plain)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Without what models write in another way than the file.
    private static func plain(_ character: Character) -> Character {
        switch character {
        case "‘", "’", "‚", "‛": "'"
        case "“", "”", "„", "‟": "\""
        case "‐", "‑", "‒", "–", "—", "―", "−": "-"
        case "\u{A0}", "\u{2002}"..."\u{200A}", "\u{202F}", "\u{205F}", "\u{3000}": " "
        default: character
        }
    }

    private static func key(_ line: Substring) -> String {
        String(String(line.map(plain)).trimmed(\.isWhitespace))
    }
}

extension StringProtocol {
    /// Each line, with the break at its end.
    fileprivate var lineRanges: [Range<Index>] {
        var ranges: [Range<Index>] = []
        var start = startIndex
        while start < endIndex {
            let end = self[start...].firstIndex(where: \.isNewline).map(index(after:)) ?? endIndex
            ranges.append(start..<end)
            start = end
        }
        return ranges
    }

    /// Without the characters at the end that are so.
    fileprivate func trimmed(_ isLeftOut: (Character) -> Bool) -> SubSequence {
        self[..<(lastIndex { !isLeftOut($0) }.map(index(after:)) ?? startIndex)]
    }
}
