import Foundation

// Finds the copy of the previous messages at the end of a reply, so that a conversation shows every message once.
//
// The rule is to hide too little rather than too much: only what goes on to the very end of the message is a quote.
// Text after a quote or between quotes is the author's own answer, and then only the part after it can be hidden. A
// forwarded message is not hidden: it is what the letter is about, unless it only continues the thread.
enum QuoteFolding {
    /// The message without the quote at its end, and the quote; nil if there is none or nothing would be left.
    static func split(_ message: ParsedMessage, followsEarlier: Bool = false) -> (reply: ParsedMessage, quote: ParsedMessage)? {
        guard followsEarlier || !isForward(subject: message.subject) else { return nil }
        var result = message, quote = message
        if let html = message.html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parts = split(html: html) else { return nil }
            result.html = parts.reply; quote.html = parts.quote
        } else {
            guard let text = message.text, let parts = split(text: text) else { return nil }
            result.text = parts.reply; quote.text = parts.quote
        }
        return (result, quote)
    }

    // MARK: - HTML

    /// Works on the original markup, before sanitizing: the marks mail programs leave are still there, and images of
    /// the hidden part are not counted as blocked. The elements left open by the cut are closed by the sanitizer.
    static func split(html: String) -> (reply: String, quote: String)? {
        let tokens = HtmlTokenizer.tokenize(html)
        var scan = Scan()
        for (index, token) in tokens.enumerated() {
            guard scan.read(token, at: index) else { break }
        }
        guard let cut = scan.cut, hasContent(tokens[..<cut]), !isForwarded(tokens[cut...]) else { return nil }
        // The empty lines that separated the answer from the quote.
        var end = cut
        while end > 0, isEmptyLine(tokens[end - 1]) { end -= 1 }
        return (markup(tokens[..<end]), styles(tokens[..<cut]) + markup(tokens[cut...]))
    }

    /// The style sheets of the message: the quote is formatted by them too.
    private static func styles(_ tokens: ArraySlice<HtmlToken>) -> String {
        var found: [HtmlToken] = [], isInside = false
        for token in tokens {
            if case .startTag("style", _, _) = token { isInside = true }
            if isInside { found.append(token) }
            if case .endTag("style") = token { isInside = false }
        }
        return markup(found[...])
    }

    private static func isEmptyLine(_ token: HtmlToken) -> Bool {
        switch token {
        case let .startTag(name, _, _): name == "br" || name == "hr"
        case let .text(text): text.allSatisfy(\.isWhitespace)
        case .comment: true
        case .endTag, .doctype: false
        }
    }

    private struct Scan {
        /// Where the quote starts, if everything read since then belongs to it.
        private(set) var start: Int?
        private var hasQuote = false
        private(set) var isFinal = false
        private var blockquotes = 0
        /// The element that wraps an attribution line and a quote ("gmail_quote"), and how many of its name are open.
        private var wrapper: (name: String, depth: Int)?
        /// The last line of text and where it starts: it may be "On …, … wrote:" above a quote.
        private var line = "", lineStart: Int?
        /// The style of the last block, for Outlook's "From: … Sent: …" under a rule.
        private var ruleStart: Int?
        private var raw: String?

        var cut: Int? { hasQuote || isFinal ? start : nil }

        /// false: the rest of the message is known to be the quote.
        mutating func read(_ token: HtmlToken, at index: Int) -> Bool {
            switch token {
            case let .startTag(name, attributes, selfClosing):
                if HtmlTokenizer.rawTextElements.contains(name) { raw = name; return true }
                let classes = (attributes.first { $0.name == "class" }?.value ?? "").lowercased().split(whereSeparator: \.isWhitespace)
                let id = attributes.first { $0.name == "id" }?.value.lowercased() ?? ""
                if blockquotes == 0, start == nil || !hasQuote,
                   QuoteFolding.finalIDs.contains(where: { id == $0 || id.hasSuffix("_" + $0) }) {
                    start = start ?? index; isFinal = true
                    return false
                }
                if name == "blockquote", !selfClosing {
                    if blockquotes == 0, start == nil { start = isAttribution(line) ? lineStart ?? index : index }
                    blockquotes += 1
                    hasQuote = true
                    line = ""; lineStart = nil
                    return true
                }
                guard blockquotes == 0 else { return true }
                if name == wrapper?.name, !selfClosing { wrapper?.depth += 1 }
                if start == nil, !selfClosing, classes.contains(where: { QuoteFolding.wrapperClasses.contains(String($0)) }) {
                    start = index
                    wrapper = (name, 1)
                }
                if name == "div" || name == "p" || name == "td" {
                    let style = (attributes.first { $0.name == "style" }?.value ?? "").lowercased()
                    if style.contains("border-top"), style.contains("solid") { ruleStart = index }
                }
                if name == "hr" { ruleStart = index }
                if QuoteFolding.lineBreaks.contains(name) { endLine() }
                if name == "img" { return own() }
            case let .endTag(name):
                if name == raw { raw = nil; return true }
                if name == "blockquote" { blockquotes = max(0, blockquotes - 1); return true }
                guard blockquotes == 0 else { return true }
                if name == wrapper?.name {
                    wrapper?.depth -= 1
                    if wrapper?.depth == 0 {
                        wrapper = nil
                        // It only wrapped text: not a quote after all.
                        if !hasQuote, !QuoteFolding.isAttribution(line) { start = nil }
                    }
                }
            case let .text(text):
                guard raw == nil, blockquotes == 0, text.contains(where: { !$0.isWhitespace && $0 != "\u{200B}" }) else { return true }
                if let ruleStart, line.isEmpty || lineStart.map({ $0 >= ruleStart }) == true {
                    let start = (line + text).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if QuoteFolding.headerWords.contains(where: { start.hasPrefix($0) }) {
                        self.start = ruleStart; isFinal = true
                        return false
                    }
                    self.ruleStart = nil
                }
                if QuoteFolding.isOriginalMessageLine(text) {
                    start = index; isFinal = true
                    return false
                }
                if lineStart == nil { lineStart = index }
                line += text
                return own()
            case .comment, .doctype: break
            }
            return true
        }

        /// The author's own content. Inside a wrapper before the quote it is the attribution line.
        private mutating func own() -> Bool {
            if hasQuote {
                start = nil; hasQuote = false; wrapper = nil
            } else if wrapper == nil, !isAttribution(line) {
                start = nil
            }
            return true
        }

        /// An attribution is often broken into two lines, so it stays until other text comes.
        private mutating func endLine() {
            guard !line.isEmpty, !isAttribution(line) else { return }
            line = ""; lineStart = nil
        }

        private func isAttribution(_ line: String) -> Bool { QuoteFolding.isAttribution(line) }
    }

    /// Gmail and those who copy it, Yahoo, Proton, Zoho, Thunderbird's line above a quote.
    private static let wrapperClasses: Set<String> = [
        "gmail_quote", "gmail_quote_container", "yahoo_quoted", "protonmail_quote", "zmail_extra", "moz-cite-prefix",
    ]
    /// Everything from an element with this id on is the previous message (Outlook).
    private static let finalIDs: Set<String> = ["appendonsend", "divrplyfwdmsg", "mail-editor-reference-message-container"]
    private static let headerWords = ["from:", "von:", "de:", "da:", "от:", "від:", "van:"]
    private static let lineBreaks: Set<String> = ["div", "p", "br", "table", "tr", "li", "ul", "ol", "h1", "h2", "h3", "hr"]

    private static func hasContent(_ tokens: ArraySlice<HtmlToken>) -> Bool {
        var raw: String?
        for token in tokens {
            switch token {
            case let .startTag(name, _, _):
                if name == "img" { return true }
                if HtmlTokenizer.rawTextElements.contains(name) { raw = name }
            case let .endTag(name): if name == raw { raw = nil }
            case let .text(text): if raw == nil, text.contains(where: { !$0.isWhitespace && $0 != "\u{200B}" }) { return true }
            case .comment, .doctype: break
            }
        }
        return false
    }

    /// Whether the hidden part begins as a forwarded message.
    private static func isForwarded(_ tokens: ArraySlice<HtmlToken>) -> Bool {
        var text = ""
        for case let .text(piece) in tokens {
            text += piece
            if text.count > 400 { break }
        }
        return isForwardedLine(String(text.prefix(400)))
    }

    private static func markup(_ tokens: ArraySlice<HtmlToken>) -> String {
        var out = "", raw: String?
        for token in tokens {
            switch token {
            case let .text(text): out += raw == nil || HtmlTokenizer.rcdataElements.contains(raw!) ? HtmlSanitizer.escapeText(text) : text
            case let .startTag(name, attributes, selfClosing):
                if HtmlTokenizer.rawTextElements.contains(name) { raw = name }
                out += "<" + name
                for attribute in attributes { out += " \(attribute.name)=\"\(HtmlSanitizer.escapeAttribute(attribute.value))\"" }
                out += selfClosing ? "/>" : ">"
            case let .endTag(name):
                if name == raw { raw = nil }
                out += "</\(name)>"
            case .comment, .doctype: break
            }
        }
        return out
    }

    // MARK: - Text

    static func split(text: String) -> (reply: String, quote: String)? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func isBlank(_ line: String) -> Bool { line.allSatisfy(\.isWhitespace) }

        var cut = lines.firstIndex(where: isOriginalMessageLine)
        if cut == nil {
            // From the end: quoted lines and empty ones between them.
            var index = lines.count
            while index > 0, lines[index - 1].hasPrefix(">") || isBlank(lines[index - 1]) { index -= 1 }
            guard let first = lines[index...].firstIndex(where: { $0.hasPrefix(">") }) else { return nil }
            cut = first
            // The attribution above it, on one line or wrapped onto two.
            if index > 0, isAttribution(lines[index - 1]) {
                cut = index - 1
            } else if index > 1, !isBlank(lines[index - 2]), isAttribution(lines[index - 2] + " " + lines[index - 1]) {
                cut = index - 2
            }
        }
        guard let cut, lines[..<cut].contains(where: { !isBlank($0) }),
              !isForwardedLine(lines[max(0, cut - 2)...].prefix(8).joined(separator: "\n")) else { return nil }
        return (lines[..<cut].joined(separator: "\n").trimmingCharacters(in: .newlines),
                lines[cut...].joined(separator: "\n").trimmingCharacters(in: .newlines))
    }

    // MARK: - Lines

    /// "On 21 Dec 2026, Ann <ann@example.com> wrote:" in the languages people around write in.
    static func isAttribution(_ line: String) -> Bool {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard line.hasSuffix(":"), line.count <= 300, line.contains(where: \.isNumber) else { return false }
        return line.contains("@") || ["wrote", "писал", "пишет", "написав", "schrieb", "écrit", "escribió", "escreveu", "ha scritto", "schreef"]
            .contains { line.contains($0) }
    }

    /// "-----Original Message-----"
    static func isOriginalMessageLine(_ line: String) -> Bool {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard line.hasPrefix("---"), line.hasSuffix("---") else { return false }
        return ["original message", "исходное сообщение", "ursprüngliche nachricht", "message d'origine", "mensaje original"]
            .contains { line.contains($0) }
    }

    private static func isForwardedLine(_ text: String) -> Bool {
        let text = text.lowercased()
        return ["forwarded message", "begin forwarded", "пересылаемое сообщение", "пересланное сообщение", "пересылаемое письмо",
                "weitergeleitete nachricht", "message transféré"].contains { text.contains($0) }
    }

    private static func isForward(subject: String) -> Bool {
        let subject = subject.trimmingCharacters(in: .whitespaces).lowercased()
        return ["fwd:", "fw:", "wg:", "tr:", "пересл:"].contains { subject.hasPrefix($0) }
    }
}
