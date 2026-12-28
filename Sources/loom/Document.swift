import AppKit
import CryptoKit
import PDFKit
import Vision

/// What someone has read of a file.
struct Known {
    /// Stands for the text that the file had then.
    let version: SHA256Digest
    /// The lines that they haven't got, or not whole.
    var missing: IndexSet

    init(_ text: String, missing: IndexSet = []) {
        version = SHA256.hash(data: Data(text.utf8))
        self.missing = missing
    }
}

/// The text in files of many kinds.
enum Document {
    /// A larger one would take the memory that the model needs.
    private static let sizeLimit = 100_000_000
    private static let formatted: Set = ["doc", "docx", "odt", "rtf"]
    private static let pictures: Set = ["bmp", "gif", "heic", "jpeg", "jpg", "png", "tif", "tiff", "webp"]

    /// Only a file that is nothing but text has an encoding, and can be saved again from it.
    static func text(of file: URL) async throws -> (text: String, encoding: String.Encoding?) {
        let kind = file.pathExtension.lowercased()
        if kind == "pdf", let document = PDFDocument(url: file) {
            return (try await text(of: document), nil)
        }
        if pictures.contains(kind) {
            // Given the file itself, Vision reports a missing one as a broken picture.
            let text = text(from: try await request.perform(on: Data(contentsOf: file)))
            return (text.isEmpty ? "[a picture without any text, and read_file sees only text]" : text, nil)
        }
        if formatted.contains(kind) {
            return (try NSAttributedString(url: file, options: [:], documentAttributes: nil).string, nil)
        }
        return try plain(data(of: file))
    }

    static func data(of file: URL) throws -> Data {
        let values = try file.resolvingSymlinksInPath()
            .resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw CommandError("it isn't a file") }
        let size = values.fileSize ?? 0
        guard size <= sizeLimit else {
            throw CommandError(
                "it has \(size.formatted(.byteCount(style: .file))), too much for this tool; "
                    + "use a command such as grep, tail or awk")
        }
        return try Data(contentsOf: file)
    }

    /// What `file` has in it, if all of that is text and none of it gets lost when it is saved again.
    static func editable(_ data: Data, of file: URL) throws -> (text: String, encoding: String.Encoding) {
        let isMoreThanText = formatted.union(pictures).union(["pdf"])
        guard !isMoreThanText.contains(file.pathExtension.lowercased()),
            case let (text, encoding?) = try plain(data)
        else {
            throw CommandError(
                "this file has more in it than text, and that would be lost; "
                    + "write a new file, or change this one with a command")
        }
        return (text, encoding)
    }

    /// Subtitles and source files from long ago often aren't in UTF-8.
    private static func plain(_ data: Data) throws -> (text: String, encoding: String.Encoding?) {
        guard !data.prefix(8192).contains(0) else { throw CommandError("it isn't a text file") }
        if let text = String(validating: data, as: UTF8.self) { return (text, .utf8) }
        let text = String(decoding: data, as: UTF8.self)
        let special = text.unicodeScalars.filter { !$0.isASCII }
        let damaged = special.count { $0 == "\u{FFFD}" }
        // If most of them are whole, it is UTF-8 with some damage.
        guard damaged * 2 > special.count else { return (text, nil) }
        var found: NSString?
        let encoding = String.Encoding(
            rawValue: NSString.stringEncoding(
                for: data, encodingOptions: [.allowLossyKey: false], convertedString: &found,
                usedLossyConversion: nil))
        guard let found = found as String?, found.data(using: encoding) == data else { return (text, nil) }
        return (found, encoding)
    }

    static func text(of document: PDFDocument) async throws -> String {
        // All of its pages would seem to be empty.
        if document.isLocked { throw CommandError("the PDF can't be read without its password") }
        var pages: [String] = []
        for page in (0..<document.pageCount).compactMap(document.page) {
            var text = page.string ?? ""
            // A scanned page is only a picture.
            if text.count < 20 {
                let size = page.bounds(for: .mediaBox).size
                let picture = page.thumbnail(
                    of: CGSize(width: size.width * 2, height: size.height * 2), for: .mediaBox)
                if let image = picture.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    text = self.text(from: try await request.perform(on: image))
                }
            }
            pages.append("[page \(pages.count + 1)]\n\(text)")
        }
        return pages.joined(separator: "\n\n")
    }

    private static var request: RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        return request
    }

    /// Keeps on one line what stands side by side, as in a table.
    private static func text(from lines: [RecognizedTextObservation]) -> String {
        func middle(_ line: RecognizedTextObservation) -> Double {
            line.boundingBox.origin.y + line.boundingBox.height / 2
        }
        var rows: [[RecognizedTextObservation]] = []
        for line in lines.sorted(by: { middle($0) > middle($1) }) {
            if let last = rows.last?.last, middle(last) - middle(line) < line.boundingBox.height / 2 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.map { row in
            row.sorted { $0.boundingBox.origin.x < $1.boundingBox.origin.x }
                .compactMap { $0.topCandidates(1).first?.string }.joined(separator: "  ")
        }.joined(separator: "\n")
    }
}
