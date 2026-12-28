import Foundation
import libxml2

/// A web page, read with the parser that comes with macOS.
final class WebPage {
    struct Link {
        let address: String
        let classes: [Substring]
        let text: String
    }

    /// What isn't text, or is the same on every page of a site.
    private static let skipped: Set<String> = [
        "aside", "button", "footer", "form", "head", "header", "iframe", "nav", "noscript", "script",
        "select", "style", "svg", "template",
    ]
    /// What stands on lines of its own.
    private static let blocks: Set<String> = [
        "article", "blockquote", "br", "dd", "div", "dt", "figcaption", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "li", "main", "ol", "p", "pre", "section", "table", "tr", "ul",
    ]

    private let document: htmlDocPtr

    init?(_ data: Data, encoding: String?) {
        // Without a word about it the parser would take the text for Latin-1.
        let encoding = encoding ?? (String(validating: data, as: UTF8.self) == nil ? nil : "utf-8")
        let options = HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_NONET.rawValue
        let document = data.withUnsafeBytes { bytes in
            htmlReadMemory(
                bytes.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(bytes.count), nil, encoding,
                Int32(options))
        }
        guard let document else { return nil }
        self.document = document
    }

    deinit { xmlFreeDoc(document) }

    /// The title and the main part, or everything when the page doesn't say which part that is.
    /// Empty for a page that its scripts have yet to fill.
    var text: String {
        guard let root = xmlDocGetRootElement(document) else { return "" }
        let title = nodes("title", in: root).first.map { text(of: $0) } ?? ""
        // In a forum or a list of news each entry is an article.
        let parts = ["main", "article"].lazy.map { name in
            self.nodes(name, in: root).map { self.text(of: $0) }.joined(separator: "\n\n")
        }
        let main = parts.first { $0.count > 500 } ?? text(of: root)
        return main.isEmpty ? "" : "\(title)\n\n\(main)"
    }

    var links: [Link] {
        guard let root = xmlDocGetRootElement(document) else { return [] }
        return nodes("a", in: root).map { node in
            Link(
                address: attribute("href", of: node),
                classes: attribute("class", of: node).split(separator: " "), text: text(of: node))
        }
    }

    /// Without those inside another one of the same name.
    private func nodes(_ name: String, in parent: xmlNodePtr) -> [xmlNodePtr] {
        children(of: parent).flatMap { self.name(of: $0) == name ? [$0] : nodes(name, in: $0) }
    }

    private func text(of node: xmlNodePtr) -> String {
        var text = ""
        for child in children(of: node) { write(child, to: &text) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ node: xmlNodePtr, to text: inout String, asIs: Bool = false) {
        if node.pointee.type == XML_TEXT_NODE, let content = node.pointee.content {
            let words = String(cString: content)
            if asIs {
                text += words
            } else {
                let isApart = text.isEmpty || text.last?.isWhitespace == true
                let line = words.replacing(#/\s+/#, with: " ")
                text += isApart ? String(line.drop { $0 == " " }) : line
            }
        }
        guard let name = name(of: node), !Self.skipped.contains(name) else { return }
        let isBlock = Self.blocks.contains(name)
        if isBlock { endLine(of: &text) }
        if name == "li" { text += "- " }
        for child in children(of: node) { write(child, to: &text, asIs: asIs || name == "pre") }
        if isBlock { endLine(of: &text) }
        if name == "td" || name == "th" { text += "  " }
    }

    private func endLine(of text: inout String) {
        while text.last == " " { text.removeLast() }
        if text.last?.isNewline == false { text += "\n" }
    }

    private func children(of node: xmlNodePtr) -> [xmlNodePtr] {
        var children: [xmlNodePtr] = []
        var next = node.pointee.children
        while let child = next {
            children.append(child)
            next = child.pointee.next
        }
        return children
    }

    /// Nil for what isn't an element.
    private func name(of node: xmlNodePtr) -> String? {
        node.pointee.type == XML_ELEMENT_NODE ? String(cString: node.pointee.name) : nil
    }

    private func attribute(_ name: String, of node: xmlNodePtr) -> String {
        var attribute = node.pointee.properties
        while let current = attribute {
            if String(cString: current.pointee.name) == name {
                return current.pointee.children?.pointee.content.map { String(cString: $0) } ?? ""
            }
            attribute = current.pointee.next
        }
        return ""
    }
}
