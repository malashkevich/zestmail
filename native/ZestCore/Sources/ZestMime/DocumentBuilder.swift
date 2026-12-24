import Foundation

// Builds a complete HTML document for WKWebView (JavaScript is off). Protection has two layers: allowlist
// sanitizing (HtmlSanitizer) and a Content-Security-Policy that forbids everything except inline styles and
// data: images (plus http/https if allowed).

enum DocumentBuilder {
    static func render(_ message: ParsedMessage, options: RenderOptions) -> RenderedMessage {
        if let html = message.html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return renderHTML(html, attachments: message.attachments, options: options)
        }
        return renderText(message.text ?? "", options: options)
    }

    /// The sanitized body without a document around it. Styles from <style> are not carried over: in another
    /// message they would affect the rest of the text too.
    static func fragment(_ message: ParsedMessage) -> String {
        if let html = message.html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let policy = UrlPolicy(allowRemote: true, inlineImages: inlineImageMap(message.attachments))
            return HtmlSanitizer(policy: policy).sanitize(html).body
        }
        let text = TextToHtml.convert((message.text ?? "").trimmingCharacters(in: .newlines))
        return text.isEmpty ? "" : "<div>\(text.replacingOccurrences(of: "\n", with: "<br>"))</div>"
    }

    // MARK: - HTML

    private static func renderHTML(_ html: String, attachments: [ParsedAttachment], options: RenderOptions) -> RenderedMessage {
        let policy = UrlPolicy(allowRemote: options.allowRemoteImages, inlineImages: inlineImageMap(attachments))
        let clean = HtmlSanitizer(policy: policy).sanitize(html)

        // In dark mode, a message without dark theme support is shown "on paper": its colors are meant for a
        // white background, and automatic recoloring breaks more than it fixes. A message without any colors or
        // images of its own (most replies written by hand) has nothing to break.
        let scheme: ColorMode
        if options.darkMode {
            scheme = clean.supportsDarkMode ? .darkAware : hasOwnColors(clean) ? .paper : .dark
        } else {
            scheme = .light
        }

        var head = baseHead(options: options, scheme: scheme, kind: "html")
        for style in clean.styles where !style.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            head += "<style>\(style)</style>\n"
        }
        let bodyStyle = clean.bodyStyle.map { " style=\"\(HtmlSanitizer.escapeAttribute($0))\"" } ?? ""
        let document = """
        <!DOCTYPE html>
        <html>
        <head>
        \(head)</head>
        <body class="zestmail-html"\(bodyStyle)>\(printedHeader(options.header))<div class="zestmail-message">\(clean.body)</div></body>
        </html>
        """
        return RenderedMessage(html: document, blockedRemoteImages: policy.blockedRemote, isOnPaper: scheme == .paper)
    }

    /// Whether the message looks as intended only on white. Errs towards "yes": the words in its text count too.
    private static func hasOwnColors(_ clean: SanitizedHTML) -> Bool {
        let marks = #"color|background|<img"#
        return ([clean.body, clean.bodyStyle ?? ""] + clean.styles)
            .contains { $0.range(of: marks, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// cid (lowercase) → data: URL for images that are parts of the message.
    static func inlineImageMap(_ attachments: [ParsedAttachment]) -> [String: String] {
        var map: [String: String] = [:]
        for attachment in attachments {
            guard let cid = attachment.contentID?.lowercased(), !cid.isEmpty else { continue }
            var type = attachment.mimeType.lowercased()
            // For an image of an undefined type (application/octet-stream), try the file extension.
            if !type.hasPrefix("image/") {
                guard let guessed = imageType(forFilename: attachment.filename) else { continue }
                type = guessed
            }
            guard type.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "/+-.".unicodeScalars.contains($0) })
            else { continue }
            map[cid] = "data:\(type);base64,\(attachment.data.base64EncodedString())"
        }
        return map
    }

    private static func imageType(forFilename name: String) -> String? {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "bmp": "image/bmp"
        case "heic": "image/heic"
        default: nil
        }
    }

    // MARK: - Text

    private static func renderText(_ text: String, options: RenderOptions) -> RenderedMessage {
        let head = baseHead(options: options, scheme: options.darkMode ? .dark : .light, kind: "text")
        let document = """
        <!DOCTYPE html>
        <html>
        <head>
        \(head)</head>
        <body class="zestmail-text">\(printedHeader(options.header))<div class="zestmail-message zestmail-plain">\(TextToHtml.convert(text))</div></body>
        </html>
        """
        return RenderedMessage(html: document, blockedRemoteImages: false)
    }

    /// The styles are inline and start from nothing: those of the message must not reach it.
    private static func printedHeader(_ header: PrintedHeader?) -> String {
        guard let header else { return "" }
        let font = "font-family: -apple-system, sans-serif; color: #1d1d1f;"
        let lines = header.lines.map { line in
            """
            <span style="all: initial; display: block; margin: 0 0 2px; font-size: 11px; line-height: 1.4; overflow-wrap: anywhere; \(font)">\
            <span style="all: initial; font-size: 11px; \(font) color: #6b6b6b;">\(HtmlSanitizer.escapeText(line.label)): </span>\
            \(HtmlSanitizer.escapeText(line.value))</span>
            """
        }.joined()
        return """
        <div style="all: initial; display: block; margin: 0 0 16px; padding: 0 0 10px; border-bottom: 1px solid #c8c8c8;">\
        <span style="all: initial; display: block; margin: 0 0 8px; font-size: 17px; font-weight: 600; line-height: 1.3; overflow-wrap: anywhere; \(font)">\
        \(HtmlSanitizer.escapeText(header.title))</span>\(lines)</div>
        """
    }

    // MARK: - Common head

    enum ColorMode {
        case light, dark, darkAware, paper
    }

    static func contentSecurityPolicy(allowRemoteImages: Bool) -> String {
        let images = allowRemoteImages ? "data: https: http:" : "data:"
        return [
            "default-src 'none'",
            "img-src \(images)",
            "style-src 'unsafe-inline'",
            "font-src data:",
            "script-src 'none'",
            "object-src 'none'",
            "frame-src 'none'",
            "child-src 'none'",
            "media-src 'none'",
            "connect-src 'none'",
            "form-action 'none'",
            "base-uri 'none'",
        ].joined(separator: "; ")
    }

    private static func baseHead(options: RenderOptions, scheme: ColorMode, kind: String) -> String {
        let colorScheme: String
        switch scheme {
        case .light, .paper: colorScheme = "light"
        case .dark: colorScheme = "dark"
        case .darkAware: colorScheme = "light dark"
        }
        let csp = contentSecurityPolicy(allowRemoteImages: options.allowRemoteImages)
        return """
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta name="referrer" content="no-referrer">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="\(colorScheme)">
        <style>\(baseStyles(scheme))</style>

        """
    }

    private static func baseStyles(_ scheme: ColorMode) -> String {
        var css = """
        :root { color-scheme: \(scheme == .darkAware ? "light dark" : (scheme == .dark ? "dark" : "light")); }
        html { -webkit-text-size-adjust: 100%; }
        body { margin: 0; padding: 16px 20px; font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; font-size: 14px; line-height: 1.45; overflow-wrap: break-word; }
        .zestmail-message { max-width: 1000px; }
        .zestmail-message img { max-width: 100%; height: auto; }
        .zestmail-message pre { white-space: pre-wrap; }
        .zestmail-text .zestmail-message { max-width: 72ch; white-space: pre-wrap; }
        .zestmail-quote { color: #6b6b6b; }
        """
        switch scheme {
        case .light:
            css += "\nbody { background: #ffffff; color: #1d1d1f; }\n.zestmail-text a { color: #0a66d8; }"
        case .paper:
            css += "\nhtml { background: #1f231f; }\nbody { background: #ffffff; color: #1d1d1f; }"
        case .dark:
            css += "\nbody { background: #1f231f; color: #e6e6e6; }\na { color: #6cb4ff; }\n.zestmail-quote { color: #9a9a9a; }"
        case .darkAware:
            css += "\n@media (prefers-color-scheme: dark) { body { background: #1f231f; color: #e6e6e6; } }"
        }
        return css
    }
}

/// Plain text → HTML: escaping, links for http(s)://, www. and mail addresses, ">" quotes.
enum TextToHtml {
    static func convert(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var out = ""
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let linked = linkify(String(line))
            if line.hasPrefix(">") {
                out += "<span class=\"zestmail-quote\">\(linked)</span>"
            } else {
                out += linked
            }
            if index < lines.count - 1 { out += "\n" }
        }
        return out
    }

    /// Escapes a string and turns addresses into links.
    static func linkify(_ line: String) -> String {
        let chars = Array(line)
        var out = ""
        var i = 0
        var plainStart = 0

        func flushPlain(upTo end: Int) {
            if end > plainStart { out += HtmlSanitizer.escapeText(String(chars[plainStart..<end])) }
        }

        while i < chars.count {
            if let (length, href) = matchLink(chars, at: i) {
                flushPlain(upTo: i)
                let label = String(chars[i..<(i + length)])
                out += "<a href=\"\(HtmlSanitizer.escapeAttribute(href))\" rel=\"noopener noreferrer\">\(HtmlSanitizer.escapeText(label))</a>"
                i += length
                plainStart = i
                continue
            }
            i += 1
        }
        flushPlain(upTo: chars.count)
        return out
    }

    private static func matchLink(_ c: [Character], at i: Int) -> (Int, String)? {
        // A link does not start in the middle of a word.
        if i > 0, c[i - 1].isLetter || c[i - 1].isNumber || c[i - 1] == "@" || c[i - 1] == "." || c[i - 1] == "/" {
            return nil
        }
        let rest = String(c[i..<min(c.count, i + 8)]).lowercased()
        if rest.hasPrefix("https://") || rest.hasPrefix("http://") || rest.hasPrefix("www.") {
            var end = i
            while end < c.count, isURLChar(c[end]) { end += 1 }
            end = trimTrailing(c, from: i, to: end)
            let label = String(c[i..<end])
            let minimum = rest.hasPrefix("www.") ? 5 : (rest.hasPrefix("https://") ? 9 : 8)
            guard label.count >= minimum else { return nil }
            let href = rest.hasPrefix("www.") ? "https://" + label : label
            guard case .keep(let safe) = UrlPolicy(allowRemote: true, inlineImages: [:]).link(href) else { return nil }
            return (end - i, safe)
        }
        if rest.hasPrefix("mailto:") {
            var end = i + 7
            while end < c.count, isURLChar(c[end]) { end += 1 }
            end = trimTrailing(c, from: i, to: end)
            guard end > i + 7 else { return nil }
            return (end - i, String(c[i..<end]))
        }
        // A mail address: local@domain.tld. Start only at the beginning of an address "word", otherwise a long
        // string without "@" would be scanned from every position.
        if isEmailLocalChar(c[i]), i == 0 || !isEmailLocalChar(c[i - 1]) {
            var at = i
            while at < c.count, isEmailLocalChar(c[at]) { at += 1 }
            guard at < c.count, c[at] == "@", at > i else { return nil }
            var end = at + 1
            while end < c.count, c[end].isLetter || c[end].isNumber || c[end] == "-" || c[end] == "." { end += 1 }
            while end > at + 1, c[end - 1] == "." || c[end - 1] == "-" { end -= 1 }
            let domain = String(c[(at + 1)..<end])
            guard domain.contains("."), !domain.hasPrefix("."), let tld = domain.split(separator: ".").last, tld.count >= 2,
                  tld.allSatisfy(\.isLetter) else { return nil }
            let address = String(c[i..<end])
            return (end - i, "mailto:" + address)
        }
        return nil
    }

    private static func isEmailLocalChar(_ ch: Character) -> Bool {
        guard ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber || "._%+-".contains(ch)
    }

    private static func isURLChar(_ ch: Character) -> Bool {
        if ch.isWhitespace { return false }
        if "<>\"`{}|\\^".contains(ch) { return false }
        // Non-ASCII characters are allowed (IDN, Cyrillic in the path), but not guillemets and the like.
        if "«»“”‘’".contains(ch) { return false }
        return true
    }

    /// Trailing punctuation is not part of the address; a closing bracket counts as trailing only if the
    /// address has no opening one.
    private static func trimTrailing(_ c: [Character], from start: Int, to end: Int) -> Int {
        var end = end
        while end > start {
            let last = c[end - 1]
            if ".,;:!?'".contains(last) {
                end -= 1
                continue
            }
            if last == ")" {
                let opens = c[start..<end].filter { $0 == "(" }.count
                let closes = c[start..<end].filter { $0 == ")" }.count
                if closes > opens {
                    end -= 1
                    continue
                }
            }
            break
        }
        return end
    }
}
