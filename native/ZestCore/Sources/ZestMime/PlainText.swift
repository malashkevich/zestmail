import Foundation

/// Text without markup: what search indexes, what the plain part of a sent message holds, what a row of the message
/// list shows.
public enum PlainText {
    // MARK: - From HTML

    /// Elements that start and end on a line of their own.
    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "center", "dd", "div", "dl", "dt", "figure", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "nav", "ol", "p", "pre", "section", "table",
        "tr", "ul",
    ]

    /// Elements whose content nobody reads.
    private static let unread: Set<String> = [
        "head", "iframe", "noscript", "script", "style", "template", "textarea", "title", "xmp",
    ]

    /// Lays a message's HTML out as lines the way a browser would: spaces in the source collapse, blocks don't share a
    /// line, a list item gets a dash.
    public static func from(html: String) -> String {
        var layout = Layout()
        var ignored: (name: String, depth: Int)?
        for token in HtmlTokenizer.tokenize(html) {
            if let current = ignored {
                switch token {
                case .startTag(name: current.name, _, selfClosing: false): ignored?.depth += 1
                case .endTag(name: current.name): ignored = current.depth == 1 ? nil : (current.name, current.depth - 1)
                // The end of the head may be left out
                case .startTag(name: "body", _, _) where current.name == "head": ignored = nil
                default: break
                }
                continue
            }
            switch token {
            case .text(let text): layout.write(text)
            case .startTag(let name, _, _) where unread.contains(name): ignored = (name, 1)
            case .startTag(name: "br", _, _): layout.breakLine()
            case .startTag(let name, _, _):
                if blocks.contains(name) { layout.startLine() }
                if name == "li" { layout.item() }
                if name == "pre" { layout.keepsSpaces = true }
            case .endTag(let name):
                if blocks.contains(name) { layout.startLine() }
                if name == "li" { layout.endItem() }
                if name == "td" || name == "th" { layout.space() }
                if name == "pre" { layout.keepsSpaces = false }
            case .comment, .doctype: break
            }
        }
        return layout.text
    }

    private struct Layout {
        private var lines: [String] = [""]
        /// A space or a dash is written only when a word follows it.
        private var owesSpace = false, owesDash = false
        var keepsSpaces = false

        var text: String {
            var result: [String] = []
            // One empty line in a row is enough, and none at the edges
            for line in lines where !(line.isEmpty && result.last?.isEmpty ?? true) { result.append(line) }
            if result.last?.isEmpty == true { result.removeLast() }
            return result.joined(separator: "\n")
        }

        private var isAtStart: Bool { lines[lines.count - 1].isEmpty }

        mutating func write(_ text: String) {
            for scalar in text.unicodeScalars {
                if keepsSpaces, scalar == "\n" { breakLine(); continue }
                if scalar.properties.isWhitespace {
                    if keepsSpaces, scalar != "\r" { put(" ") } else { space() }
                } else {
                    put(scalar)
                }
            }
        }

        private mutating func put(_ scalar: Unicode.Scalar) {
            let last = lines.count - 1
            if owesDash { lines[last] += "- " } else if owesSpace, !isAtStart { lines[last] += " " }
            (owesDash, owesSpace) = (false, false)
            lines[last].unicodeScalars.append(scalar)
        }

        mutating func space() { owesSpace = true }
        mutating func item() { owesDash = true }
        /// An item without a word in it gets no dash.
        mutating func endItem() { owesDash = false }

        /// The next word goes on a new line, unless the current one is still empty.
        mutating func startLine() {
            if !isAtStart { breakLine() }
        }

        mutating func breakLine() {
            owesSpace = false
            lines.append("")
        }
    }

    // MARK: - One line

    /// The beginning of a text as a single line. Quoted lines and the web addresses that text versions of newsletters
    /// put in angle brackets after every link are left out: in a list of messages they only take space.
    public static func line(of text: String, limit: Int = 140) -> String {
        var words: [Substring] = [], length = 0
        for line in text.split(whereSeparator: \.isNewline) where line.first != ">" {
            for word in withoutAddresses(line).split(whereSeparator: \.isWhitespace) {
                words.append(word)
                length += word.count + 1
                if length > limit { return String(words.joined(separator: " ").prefix(limit)) }
            }
        }
        return words.joined(separator: " ")
    }

    private static func withoutAddresses(_ line: Substring) -> Substring {
        var kept = "", rest = line
        while let open = rest.firstIndex(of: "<") {
            kept += rest[..<open]
            let inside = rest[rest.index(after: open)...]
            let address = inside.prefix { $0 != ">" && !$0.isWhitespace }
            if let scheme = address.firstRange(of: "://"), ["http", "https"].contains(address[..<scheme.lowerBound].lowercased()) {
                kept += " "
                rest = inside[address.endIndex...]
                if rest.first == ">" { rest.removeFirst() }
            } else {
                kept += "<"
                rest = inside
            }
        }
        return Substring(kept + rest)
    }
}

extension ParsedMessage {
    /// What the message list shows under the subject: the start of the text part or, without one, of the HTML.
    public func previewText(length: Int = 140) -> String {
        let written = text.map { PlainText.line(of: $0, limit: length) } ?? ""
        if !written.isEmpty { return written }
        // Only quotes in the text part: the HTML would say the same
        if let text, !text.allSatisfy(\.isWhitespace) { return "" }
        return html.map { PlainText.line(of: PlainText.from(html: $0), limit: length) } ?? ""
    }
}
