import Foundation
import PDFKit

/// Searches the web and reads its pages. Needs no account.
struct Web: Sendable {
    /// Pages that a search reads right away.
    private static let pagesAtOnce = 3
    private static let sizeLimit = 10_000_000

    /// For a page that was asked for.
    private let session = Self.session(timeout: 60)
    /// For those that come along with a search, which soon goes on without the slow ones.
    private let quickSession = Self.session(timeout: 4)

    private static func session(timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = min(timeout, 20)
        // The one above begins anew with everything that arrives, and some pages come in drops.
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration)
    }

    /// The first results for `query`, each with its title, its address and a few words from the page. The
    /// first pages that aren't in `known` come with the part that fits the query and the user's `request`
    /// best, up to `size` characters in all, so that the model seldom has to open them one after the other.
    func search(
        _ query: String, for request: String, known: Set<String>, size: Int
    ) async throws -> (text: String, pages: [String], wholePages: [String]) {
        let address = URL(string: "https://html.duckduckgo.com/html/")!
            .appending(queryItems: [URLQueryItem(name: "q", value: query)])
        let page = try await get(address, with: session)
        var results: [(address: String, text: String)] = []
        for link in WebPage(page.data, encoding: page.encoding)?.links ?? [] {
            if link.classes.contains("result__a") {
                // Results lead through a page that counts the clicks and carries the real address.
                let parts = URLComponents(string: link.address)
                let target = parts?.queryItems?.first { $0.name == "uddg" }?.value ?? link.address
                results.append((target, "\(link.text)\n\(target)"))
            } else if link.classes.contains("result__snippet"), !results.isEmpty {
                results[results.count - 1].text += "\n\(link.text)"
            }
        }
        guard !results.isEmpty else {
            throw CommandError("the search found nothing; try fewer words, without quotes")
        }
        results = Array(results.prefix(8))
        // The query is often more general than what the user wants to know. In a long request, though, most
        // words have nothing to do with it.
        let words = query.words.union(request.count < 300 ? request.words : [])
        let new = results.indices.filter { !known.contains(results[$0].address) }.prefix(Self.pagesAtOnce)
        let pages = await withTaskGroup { group in
            for index in new {
                let address = results[index].address
                group.addTask { (index, await text(at: address)) }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        var wholePages: [String] = []
        for (index, text) in pages {
            let part = Self.part(of: text, with: words, size: size / Self.pagesAtOnce)
            let isWhole = part.count == text.count
            if isWhole { wholePages.append(results[index].address) }
            results[index].text += "\n\(isWhole ? "The page" : "Part of the page"):\n\(part)"
        }
        let text = results.map(\.text).joined(separator: "\n\n")
        return (text, pages.keys.map { results[$0].address }, wholePages)
    }

    /// Nil when the page can't be read soon. The search still has the few words about it.
    private func text(at address: String) async -> String? {
        guard let address = URL(string: address),
            let page = try? await get(address, with: quickSession), page.type?.contains("html") == true,
            let text = WebPage(page.data, encoding: page.encoding)?.text, !text.isEmpty
        else { return nil }
        return text
    }

    /// The beginning of a page, and what follows from the place on that has the most of `words`. The fewer
    /// lines of the page have a word, the more it counts. Of 44 answers 40 are in there. In the lines around
    /// the words alone, without the beginning, there were 26.
    private static func part(of text: String, with words: Set<Substring>, size: Int) -> String {
        guard text.count > size else { return text }
        let lines = text.split(separator: "\n").map { $0.prefix(size) }
        let lengths = lines.map { $0.count + 1 }
        func end(from start: Int, room: Int) -> Int {
            var (end, left) = (start, room)
            while end < lines.count, lengths[end] <= left {
                left -= lengths[end]
                end += 1
            }
            return end
        }
        let opening = end(from: 0, room: size / 3)
        let room = size - lengths[..<opening].reduce(0, +)

        let found = lines.map { words.intersection(String($0).words) }
        let counts = found.joined().reduce(into: [:]) { $0[$1, default: 0] += 1 }
        var best = (start: opening, value: 0.0)
        for start in lines.indices.dropFirst(opening) where !found[start].isEmpty {
            let value = Set(found[start..<max(end(from: start, room: room), start + 1)].joined())
                .reduce(0) { $0 + 1 / log2(1 + Double(counts[$1]!)) }
            if value > best.value { best = (start, value) }
        }
        let rest = lines[best.start...].prefix(max(end(from: best.start, room: room) - best.start, 1))
        return String((lines[..<opening] + rest).joined(separator: "\n").prefix(size))
    }

    /// The text of a page, without its menus.
    func read(_ address: URL) async throws -> String {
        let page = try await get(address, with: session)
        let type = page.type ?? "unknown data"
        if type.contains("html") {
            let text = WebPage(page.data, encoding: page.encoding)?.text ?? ""
            guard !text.isEmpty else {
                throw CommandError("the page is empty until its scripts run")
            }
            return text
        }
        if type == "application/pdf", let document = PDFDocument(data: page.data) {
            return try await Document.text(of: document)
        }
        guard type.contains(#/^text\/|json|xml|javascript|yaml/#) else {
            throw CommandError("there is no text at that address, but \(type)")
        }
        return String(decoding: page.data, as: UTF8.self)
    }

    private func get(
        _ address: URL, with session: URLSession
    ) async throws -> (data: Data, type: String?, encoding: String?) {
        var request = URLRequest(url: address)
        request.setValue("Mozilla/5.0 (compatible; loom/\(Loom.version))", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw CommandError("the address must begin with http:// or https://")
        }
        guard response.statusCode == 200 else {
            throw CommandError("the server answered with status \(response.statusCode)")
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            guard data.count < Self.sizeLimit else {
                throw CommandError("it is larger than \(Self.sizeLimit / 1_000_000) MB")
            }
        }
        return (data, response.mimeType, response.textEncodingName)
    }
}

extension String {
    /// Its words, without regard to case, accents and what stands between them. Where words follow each other
    /// without a space, as in Chinese, every two characters in a row are one.
    var words: Set<Substring> {
        let plain = folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var words: Set<Substring> = []
        for var rest in plain.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            while let first = rest.first {
                let run = rest.prefix { $0.isAsian == first.isAsian }
                rest = rest[run.endIndex...]
                if first.isAsian, run.count > 1 {
                    words.formUnion(run.indices.dropLast().map { run[$0...run.index(after: $0)] })
                } else {
                    words.insert(run)
                }
            }
        }
        return words
    }
}

extension Character {
    /// Whether it comes after the alphabets of Europe and the Near East in Unicode. Some languages there do
    /// put spaces between words, but pairs find those too.
    fileprivate var isAsian: Bool { unicodeScalars.first!.value >= 0x800 }
}
