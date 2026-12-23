import Foundation

// Allowlist sanitizing of a message's HTML. A token stream → new HTML built from scratch: only tags and
// attributes from the lists, all values in double quotes and escaped, all text escaped, open elements closed.
// The browser is left with no ambiguous markup it could read differently than we did.
//
// Elements fall into three groups:
// - allowed ones (formatting, tables, images, links) are output with checked attributes;
// - dangerous containers (script, iframe, svg, template, select…) are dropped with their content;
// - for everything else (form, button, meta, link, base, object, unknown tags) only the tag is dropped and the
//   text inside stays, as in DOMPurify.

struct SanitizedHTML {
    var body: String
    /// The sanitized content of <style> elements, in order.
    var styles: [String]
    /// The sanitized style attribute for <body> (from bgcolor, text, background, style of the message body).
    var bodyStyle: String?
    /// The message itself declared dark theme support (meta color-scheme or prefers-color-scheme in CSS).
    var supportsDarkMode: Bool
}

struct HtmlSanitizer {
    let policy: UrlPolicy
    private var css: CssSanitizer { CssSanitizer(policy: policy) }

    static let allowedTags: Set<String> = [
        "a", "abbr", "acronym", "address", "article", "aside", "b", "bdi", "bdo", "big", "blockquote",
        "br", "caption", "center", "cite", "code", "col", "colgroup", "dd", "del", "details", "dfn",
        "dir", "div", "dl", "dt", "em", "figcaption", "figure", "font", "footer", "h1", "h2", "h3", "h4",
        "h5", "h6", "header", "hgroup", "hr", "i", "img", "ins", "kbd", "li", "main", "mark", "menu",
        "nav", "ol", "p", "picture", "pre", "q", "rp", "rt", "ruby", "s", "samp", "section", "small",
        "span", "strike", "strong", "sub", "summary", "sup", "table", "tbody", "td", "tfoot", "th",
        "thead", "time", "tr", "tt", "u", "ul", "var", "wbr",
    ]

    static let voidTags: Set<String> = ["br", "col", "hr", "img", "wbr"]

    /// Dropped together with their content. The tokenizer already returns raw elements (script, iframe…) as one
    /// piece of text; for the others we count nesting.
    static let droppedWithContent: Set<String> = [
        "script", "noscript", "template", "iframe", "noembed", "noframes", "xmp", "plaintext",
        "textarea", "select", "svg", "math", "frameset", "title",
    ]

    static let globalAttributes: Set<String> = [
        "align", "bgcolor", "border", "class", "color", "dir", "height", "id", "lang", "nowrap",
        "role", "style", "title", "valign", "width", "hspace", "vspace", "translate",
    ]

    static let tagAttributes: [String: Set<String>] = [
        "a": ["href", "name"],
        "img": ["src", "srcset", "alt", "sizes"],
        "font": ["face", "size"],
        "table": ["cellpadding", "cellspacing", "frame", "rules", "summary", "background"],
        "td": ["colspan", "rowspan", "headers", "scope", "abbr", "axis", "char", "charoff", "background"],
        "th": ["colspan", "rowspan", "headers", "scope", "abbr", "axis", "char", "charoff", "background"],
        "tr": ["char", "charoff", "background"],
        "tbody": ["char", "charoff"], "thead": ["char", "charoff"], "tfoot": ["char", "charoff"],
        "col": ["span", "char", "charoff"], "colgroup": ["span", "char", "charoff"],
        "ol": ["start", "type", "reversed", "compact"], "ul": ["type", "compact"], "li": ["type", "value"],
        "br": ["clear"], "hr": ["size", "noshade"], "details": ["open"],
        "time": ["datetime"], "del": ["datetime"], "ins": ["datetime"],
        "pre": ["wrap"], "dir": ["compact"], "menu": ["compact"],
    ]

    /// Opening such a tag closes an open one of the same kind (`<p>a<p>b`, `<li>`, table cells).
    private static let selfClosingSiblings: [String: Set<String>] = [
        "p": ["p"], "li": ["li"], "dt": ["dt", "dd"], "dd": ["dt", "dd"],
        "tr": ["tr", "td", "th"], "td": ["td", "th"], "th": ["td", "th"],
        "thead": ["tbody", "tfoot", "tr", "td", "th"], "tbody": ["thead", "tbody", "tr", "td", "th"],
        "tfoot": ["thead", "tbody", "tr", "td", "th"],
    ]

    /// Elements whose boundary automatic closing does not cross.
    private static let scopeBoundaries: Set<String> = ["table", "ul", "ol", "dl", "div", "blockquote", "td", "th"]

    /// We don't open nested elements deeper than this (the tag is dropped, the text stays): protection from
    /// messages with tens of thousands of unclosed <div>, which would otherwise cost quadratic time.
    static let maxDepth = 256

    func sanitize(_ html: String) -> SanitizedHTML {
        var out = ""
        var styles: [String] = []
        var stack: [String] = []
        var bodyStyle: String?
        var supportsDark = false
        var skipping: (name: String, depth: Int)?
        var inStyle = false

        for token in HtmlTokenizer.tokenize(html) {
            // Inside a dropped container we only track nesting.
            if let current = skipping {
                switch token {
                case .startTag(let name, _, let selfClosing) where name == current.name && !selfClosing:
                    skipping = (current.name, current.depth + 1)
                case .endTag(let name) where name == current.name:
                    skipping = current.depth <= 1 ? nil : (current.name, current.depth - 1)
                default:
                    break
                }
                continue
            }

            switch token {
            case .text(let text):
                if inStyle {
                    let cleaned = css.clean(text)
                    if cleaned.range(of: "prefers-color-scheme", options: .caseInsensitive) != nil,
                       cleaned.range(of: "dark", options: .caseInsensitive) != nil {
                        supportsDark = true
                    }
                    styles.append(cleaned)
                } else {
                    out += Self.escapeText(text)
                }

            case .comment, .doctype:
                break

            case .endTag(let name):
                if name == "style" {
                    inStyle = false
                    continue
                }
                guard Self.allowedTags.contains(name), !Self.voidTags.contains(name) else { continue }
                // An extra closing tag (without an open one) is skipped, otherwise we close everything up to
                // it.
                if let index = stack.lastIndex(of: name) {
                    while stack.count > index {
                        out += "</\(stack.removeLast())>"
                    }
                }

            case .startTag(let name, let attributes, let selfClosing):
                if name == "style" {
                    // The tokenizer returns the content of style as one text up to </style> ("/>" does not
                    // count).
                    inStyle = true
                    continue
                }
                if name == "meta" {
                    let metaName = attributes.first { $0.name == "name" }?.value.lowercased() ?? ""
                    if metaName == "color-scheme" || metaName == "supported-color-schemes",
                       let content = attributes.first(where: { $0.name == "content" })?.value,
                       content.lowercased().contains("dark") {
                        supportsDark = true
                    }
                    continue
                }
                if name == "body" {
                    bodyStyle = bodyStyleFrom(attributes)
                    continue
                }
                if Self.droppedWithContent.contains(name) {
                    // For raw elements (script…) "/>" means nothing: the content still goes on until the
                    // closing tag.
                    if HtmlTokenizer.rawTextElements.contains(name) || name == "plaintext" || !selfClosing {
                        skipping = (name, 1)
                    }
                    continue
                }
                guard Self.allowedTags.contains(name) else { continue }
                if !Self.voidTags.contains(name), stack.count >= Self.maxDepth { continue }

                if let closes = Self.selfClosingSiblings[name] {
                    while let top = stack.last, closes.contains(top) {
                        out += "</\(stack.removeLast())>"
                    }
                    // <tr> inside an open cell or <li> inside a nested list item: close up to the common
                    // ancestor.
                    if let index = stack.lastIndex(where: { closes.contains($0) }),
                       !stack[(index + 1)...].contains(where: Self.scopeBoundaries.contains) {
                        while stack.count > index { out += "</\(stack.removeLast())>" }
                    }
                }

                out += "<" + name
                for attribute in cleanAttributes(attributes, tag: name) {
                    out += " \(attribute.name)=\"\(Self.escapeAttribute(attribute.value))\""
                }
                out += ">"
                if !Self.voidTags.contains(name) {
                    stack.append(name)
                }
            }
        }
        while let open = stack.popLast() { out += "</\(open)>" }

        return SanitizedHTML(body: out, styles: styles, bodyStyle: bodyStyle, supportsDarkMode: supportsDark)
    }

    // MARK: - Attributes

    private func cleanAttributes(_ attributes: [HtmlAttr], tag: String) -> [HtmlAttr] {
        var result: [HtmlAttr] = []
        let tagSpecific = Self.tagAttributes[tag] ?? []
        for attribute in attributes {
            let name = attribute.name
            let allowed = Self.globalAttributes.contains(name) || tagSpecific.contains(name)
                || (name.hasPrefix("aria-") && name.count > 5 && name.allSatisfy { $0.isLetter || $0 == "-" })
            guard allowed else { continue }
            switch name {
            case "href":
                if case .keep(let url) = policy.link(attribute.value) {
                    result.append(HtmlAttr(name: "href", value: url))
                }
            case "src", "background":
                if case .keep(let url) = policy.image(attribute.value) {
                    result.append(HtmlAttr(name: name, value: url))
                }
            case "srcset":
                let kept = UrlPolicy.srcsetCandidates(attribute.value).compactMap { candidate -> String? in
                    guard case .keep(let url) = policy.image(candidate.url) else { return nil }
                    return candidate.descriptor.isEmpty ? url : "\(url) \(candidate.descriptor)"
                }
                if !kept.isEmpty { result.append(HtmlAttr(name: "srcset", value: kept.joined(separator: ", "))) }
            case "style":
                let cleaned = css.clean(attribute.value)
                if !cleaned.trimmingCharacters(in: .whitespaces).isEmpty {
                    result.append(HtmlAttr(name: "style", value: cleaned))
                }
            default:
                result.append(attribute)
            }
        }
        if tag == "a", result.contains(where: { $0.name == "href" }) {
            result.append(HtmlAttr(name: "rel", value: "noopener noreferrer"))
        }
        return result
    }

    /// The look of the message's <body> is moved to our <body> through style: a div has no bgcolor.
    private func bodyStyleFrom(_ attributes: [HtmlAttr]) -> String? {
        var declarations: [String] = []
        for attribute in attributes {
            switch attribute.name {
            case "bgcolor":
                if let color = Self.safeColor(attribute.value) { declarations.append("background-color: \(color)") }
            case "text":
                if let color = Self.safeColor(attribute.value) { declarations.append("color: \(color)") }
            case "background":
                if case .keep(let url) = policy.image(attribute.value) {
                    declarations.append("background-image: url(\(CssSanitizer.quoted(url)))")
                }
            default:
                break
            }
        }
        if let style = attributes.first(where: { $0.name == "style" })?.value {
            declarations.append(css.clean(style))
        }
        let joined = declarations.joined(separator: "; ").trimmingCharacters(in: .whitespaces)
        return joined.isEmpty ? nil : joined
    }

    /// A color from an attribute: "#fff", "red", "rgb(1,2,3)", without characters that could break out of the
    /// value.
    private static func safeColor(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 40,
              trimmed.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "#(),.% ".unicodeScalars.contains($0) })
        else { return nil }
        return trimmed
    }

    // MARK: - Escaping

    static func escapeText(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for c in text.unicodeScalars {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\0": out += "\u{FFFD}"
            default: out.unicodeScalars.append(c)
            }
        }
        return out
    }

    static func escapeAttribute(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.utf8.count)
        for c in value.unicodeScalars {
            switch c {
            case "&": out += "&amp;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\0": out += "\u{FFFD}"
            default: out.unicodeScalars.append(c)
            }
        }
        return out
    }
}
