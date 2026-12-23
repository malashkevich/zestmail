import Foundation

// A tolerant HTML tokenizer modelled on the states of the HTML5 tokenizer: tags, attributes (quoted and
// unquoted), comments, "raw" elements (script, style, textarea…). It does not build a tree: a token stream is
// enough for sanitizing, and the output is assembled anew from allowed tags with escaping anyway, so
// differences from the browser's parsing affect only what is shown and never let markup past the lists.

enum HtmlToken: Equatable {
    /// Text with entities already decoded.
    case text(String)
    /// The name in lowercase; attributes in order of appearance, names in lowercase, values decoded.
    case startTag(name: String, attributes: [HtmlAttr], selfClosing: Bool)
    case endTag(name: String)
    case comment
    case doctype
}

struct HtmlAttr: Equatable {
    var name: String
    var value: String
}

struct HtmlTokenizer {
    /// Elements whose content is raw text up to the closing tag (not markup).
    static let rawTextElements: Set<String> = [
        "script", "style", "xmp", "iframe", "noembed", "noframes", "noscript", "textarea", "title",
    ]
    /// Those of them where entities are still decoded (RCDATA).
    static let rcdataElements: Set<String> = ["textarea", "title"]

    private let s: [Unicode.Scalar]
    private var i = 0
    private var rawTextEnd: String?
    private var plaintext = false

    init(_ html: String) {
        s = Array(html.unicodeScalars)
    }

    static func tokenize(_ html: String) -> [HtmlToken] {
        var tokenizer = HtmlTokenizer(html)
        var tokens: [HtmlToken] = []
        while let token = tokenizer.next() { tokens.append(token) }
        return tokens
    }

    mutating func next() -> HtmlToken? {
        while i < s.count {
            if plaintext {
                let text = string(i, s.count)
                i = s.count
                return .text(text)
            }
            if let end = rawTextEnd {
                rawTextEnd = nil
                let start = i
                let close = findRawTextClose(end, from: i) ?? s.count
                i = close
                if close > start {
                    let raw = string(start, close)
                    return .text(Self.rcdataElements.contains(end) ? HtmlEntities.decode(raw) : raw)
                }
                continue
            }
            if s[i] == "<" {
                let before = i
                if let token = readMarkup() { return token }
                // A tag cut off by the end of the document swallowed the rest.
                if i != before { continue }
            }
            if let text = readText() { return .text(text) }
        }
        return nil
    }

    // MARK: - Text

    private mutating func readText() -> String? {
        let start = i
        // Always take the first character: it may be a "<" that did not start a tag.
        i += 1
        while i < s.count, s[i] != "<" { i += 1 }
        return HtmlEntities.decode(string(start, i))
    }

    // MARK: - Markup

    /// Tries to read a tag, a comment or a declaration from the position of "<". nil means it is just text.
    private mutating func readMarkup() -> HtmlToken? {
        let start = i
        guard start + 1 < s.count else { return nil }
        let c = s[start + 1]
        if c == "!" {
            if matches("<!--", at: start) { return readComment() }
            // <!DOCTYPE>, <![CDATA[ and other declarations are a "bogus comment" up to ">".
            let isDoctype = matchesCaseInsensitive("<!doctype", at: start)
            i = indexAfter(">", from: start + 2)
            return isDoctype ? .doctype : .comment
        }
        if c == "?" {
            i = indexAfter(">", from: start + 2)
            return .comment
        }
        if c == "/" {
            guard start + 2 < s.count else { return nil }
            if s[start + 2] == ">" {
                // The browser simply drops "</>".
                i = start + 3
                return .comment
            }
            guard isAsciiAlpha(s[start + 2]) else {
                i = indexAfter(">", from: start + 2)
                return .comment
            }
            return readEndTag()
        }
        guard isAsciiAlpha(c) else { return nil }
        return readStartTag()
    }

    private mutating func readComment() -> HtmlToken {
        var j = i + 4
        // "<!-->" and "<!--->" are an empty comment.
        if j < s.count, s[j] == ">" { i = j + 1; return .comment }
        if j + 1 < s.count, s[j] == "-", s[j + 1] == ">" { i = j + 2; return .comment }
        while j < s.count {
            if s[j] == "-", j + 2 < s.count, s[j + 1] == "-", s[j + 2] == ">" { i = j + 3; return .comment }
            if s[j] == "-", j + 3 < s.count, s[j + 1] == "-", s[j + 2] == "!", s[j + 3] == ">" { i = j + 4; return .comment }
            j += 1
        }
        i = s.count
        return .comment
    }

    private mutating func readEndTag() -> HtmlToken? {
        var j = i + 2
        let nameStart = j
        while j < s.count, !isSpace(s[j]), s[j] != "/", s[j] != ">" { j += 1 }
        let name = string(nameStart, j).lowercased()
        // The attributes of a closing tag are not needed, but quotes in them must be passed as quotes.
        guard let end = skipAttributes(from: j) else {
            // A tag cut off by the end of the document disappears completely, per HTML5.
            i = s.count
            return nil
        }
        i = end
        return .endTag(name: name)
    }

    private mutating func readStartTag() -> HtmlToken? {
        var j = i + 1
        let nameStart = j
        while j < s.count, !isSpace(s[j]), s[j] != "/", s[j] != ">" { j += 1 }
        let name = string(nameStart, j).lowercased()
        var attributes: [HtmlAttr] = []
        var seen = Set<String>()
        var selfClosing = false

        while true {
            while j < s.count, isSpace(s[j]) || s[j] == "/" {
                if s[j] == "/", j + 1 < s.count, s[j + 1] == ">" { selfClosing = true }
                j += 1
            }
            guard j < s.count else {
                i = s.count
                return nil
            }
            if s[j] == ">" {
                j += 1
                break
            }
            selfClosing = false
            // An attribute name: the first character may be "=", then up to whitespace, "/", ">" or "=".
            let attrStart = j
            j += 1
            while j < s.count, !isSpace(s[j]), s[j] != "/", s[j] != ">", s[j] != "=" { j += 1 }
            let attrName = string(attrStart, j).lowercased()
            while j < s.count, isSpace(s[j]) { j += 1 }
            var value = ""
            if j < s.count, s[j] == "=" {
                j += 1
                while j < s.count, isSpace(s[j]) { j += 1 }
                if j < s.count, s[j] == "\"" || s[j] == "'" {
                    let quote = s[j]
                    j += 1
                    let valueStart = j
                    while j < s.count, s[j] != quote { j += 1 }
                    guard j < s.count else {
                        i = s.count
                        return nil
                    }
                    value = string(valueStart, j)
                    j += 1
                } else {
                    let valueStart = j
                    while j < s.count, !isSpace(s[j]), s[j] != ">" { j += 1 }
                    value = string(valueStart, j)
                }
            }
            // The browser ignores a repeated attribute, the first one wins.
            if !seen.contains(attrName) {
                seen.insert(attrName)
                attributes.append(HtmlAttr(name: attrName, value: HtmlEntities.decode(value, inAttribute: true)))
            }
        }

        i = j
        if name == "plaintext" {
            plaintext = true
        } else if Self.rawTextElements.contains(name) {
            rawTextEnd = name
        }
        return .startTag(name: name, attributes: attributes, selfClosing: selfClosing)
    }

    /// Goes through attributes (with quotes) up to ">"; returns the position after it, nil if the document
    /// ended.
    private func skipAttributes(from start: Int) -> Int? {
        var j = start
        while j < s.count {
            let c = s[j]
            if c == ">" { return j + 1 }
            if c == "=" {
                j += 1
                while j < s.count, isSpace(s[j]) { j += 1 }
                if j < s.count, s[j] == "\"" || s[j] == "'" {
                    let quote = s[j]
                    j += 1
                    while j < s.count, s[j] != quote { j += 1 }
                    guard j < s.count else { return nil }
                    j += 1
                }
                continue
            }
            j += 1
        }
        return nil
    }

    /// The position of "</name" followed by whitespace, "/" or ">" (case-insensitive).
    private func findRawTextClose(_ name: String, from start: Int) -> Int? {
        let target = Array(name.unicodeScalars)
        var j = start
        while j + 1 + target.count < s.count {
            if s[j] == "<", s[j + 1] == "/" {
                var k = 0
                while k < target.count, lower(s[j + 2 + k]) == target[k] { k += 1 }
                if k == target.count {
                    let after = j + 2 + k
                    if after >= s.count || isSpace(s[after]) || s[after] == "/" || s[after] == ">" {
                        return j
                    }
                }
            }
            j += 1
        }
        return nil
    }

    // MARK: - Helpers

    private func string(_ from: Int, _ to: Int) -> String {
        String(String.UnicodeScalarView(s[from..<to]))
    }

    private func indexAfter(_ c: Unicode.Scalar, from start: Int) -> Int {
        var j = start
        while j < s.count {
            if s[j] == c { return j + 1 }
            j += 1
        }
        return s.count
    }

    private func matches(_ prefix: String, at index: Int) -> Bool {
        let p = Array(prefix.unicodeScalars)
        guard index + p.count <= s.count else { return false }
        for k in 0..<p.count where s[index + k] != p[k] { return false }
        return true
    }

    private func matchesCaseInsensitive(_ prefix: String, at index: Int) -> Bool {
        let p = Array(prefix.unicodeScalars)
        guard index + p.count <= s.count else { return false }
        for k in 0..<p.count where lower(s[index + k]) != p[k] { return false }
        return true
    }

    private func lower(_ c: Unicode.Scalar) -> Unicode.Scalar {
        (0x41...0x5A).contains(c.value) ? Unicode.Scalar(c.value + 0x20)! : c
    }

    private func isAsciiAlpha(_ c: Unicode.Scalar) -> Bool {
        (0x41...0x5A).contains(c.value) || (0x61...0x7A).contains(c.value)
    }

    private func isSpace(_ c: Unicode.Scalar) -> Bool {
        c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{0C}"
    }
}
