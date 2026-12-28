import Foundation

/// What a change does to a text, line by line.
@MainActor
enum Diff {
    private static let context = 2
    private static let limit = 40

    /// The lines that go and come, numbered, with a few around them.
    static func lines(from old: String, to new: String) -> [Line] {
        let before = rows(of: old)
        let after = rows(of: new)
        var removed: Set<Int> = []
        var inserted: Set<Int> = []
        // Comparing takes memory that grows with the square of the difference.
        if Set(before).symmetricDifference(after).count > 3000 {
            removed.formUnion(before.indices)
            inserted.formUnion(after.indices)
        } else {
            for change in after.difference(from: before) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
        }

        var rows: [(mark: Character, line: String)] = []
        var (i, j) = (0, 0)
        while i < before.count || j < after.count {
            if removed.contains(i) {
                rows.append(("-", row(i, before[i])))
                i += 1
            } else if inserted.contains(j) {
                rows.append(("+", row(j, after[j])))
                j += 1
            } else {
                rows.append((" ", row(j, after[j])))
                i += 1
                j += 1
            }
        }

        let changed = rows.indices.filter { rows[$0].mark != " " }
        let near = Set(changed.flatMap { $0 - context...$0 + context }).sorted().filter(rows.indices.contains)
        let shown = near.prefix(limit).map { index in
            let style: Style = rows[index].mark == "-" ? .red : rows[index].mark == "+" ? .green : .dim
            return line("\(rows[index].mark) \(rows[index].line)", style)
        }
        let left = near.count - shown.count
        return shown + (left > 0 ? [line("… \(left) more lines", .dim)] : [])
    }

    private static func rows(of text: String) -> [String] {
        let rows = text.components(separatedBy: "\n")
        return rows.last == "" ? rows.dropLast() : rows
    }

    private static func row(_ index: Int, _ text: String) -> String {
        String(format: "%4d  ", index + 1) + text
    }

    private static func line(_ text: String, _ style: Style) -> Line {
        Line(source: .tools, lead: [Cell]("     "), text: [Cell](text, style), indent: 13)
    }
}
