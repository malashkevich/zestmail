import Foundation

/// The user's signature in a message. It sits in an element of its own, so that it can be swapped for another one and told
/// from what the user has written. The editor (native/editor/editor.js) knows the same class.
public enum MessageSignature {
    private static let marker = "<div class=\"zest-signature\""

    /// A signature from plain text. nil: there is nothing but spaces in it. Every line is a paragraph, as if it was typed in
    /// the editor.
    public static func html(_ text: String) -> String? {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { "<p>\(HtmlSanitizer.escapeText(String($0)))</p>" }.joined()
    }

    /// A signature from outside, made as safe as a displayed message. Links and remote images stay as they are: they are
    /// for the recipient. nil: nothing is left to see.
    public static func sanitized(_ html: String) -> String? {
        let safe = HtmlSanitizer(policy: UrlPolicy(allowRemote: true, inlineImages: [:])).sanitize(html).body
        return isEmpty(safe) ? nil : safe
    }

    /// There is neither text nor a picture.
    public static func isEmpty(_ html: String) -> Bool { imageCount(html) == 0 && PlainText.from(html: html).allSatisfy(\.isWhitespace) }

    /// The body of a message that has only the signature so far: a line to write on and an empty one above the signature.
    public static func body(_ signature: String) -> String { "<p></p><p></p>\(marker)>\(signature)</div>" }

    /// The message's HTML around the signature and the signature itself. nil: there is none.
    public static func split(_ html: String) -> (before: String, signature: String, after: String)? {
        guard let start = html.range(of: marker), let open = html[start.upperBound...].firstIndex(of: ">") else { return nil }
        let content = html.index(after: open)
        var depth = 1, position = content
        while let tag = html.range(of: "<(/?)div(?=[\\s>/])", options: [.regularExpression, .caseInsensitive], range: position..<html.endIndex) {
            depth += html[tag].hasPrefix("</") ? -1 : 1
            position = tag.upperBound
            if depth == 0 {
                let end = html[position...].firstIndex(of: ">").map(html.index(after:)) ?? html.endIndex
                return (String(html[..<start.lowerBound]), String(html[content..<tag.lowerBound]), String(html[end...]))
            }
        }
        return (String(html[..<start.lowerBound]), String(html[content...]), "")
    }

    /// What the user has written, without the signature.
    public static func removed(from html: String) -> String { split(html).map { $0.before + $0.after } ?? html }

    /// Drafts of earlier versions have a signature of plain paragraphs, with nothing around them. Puts it in its element.
    /// nil: it is there already, or the user has changed it, so that it can't be told from the text.
    public static func marked(plain signature: String, in html: String) -> String? {
        let lines = signature.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).map(words)
        guard split(html) == nil, lines.contains(where: { !$0.isEmpty }),
              let expression = try? NSRegularExpression(pattern: "<p(?:\\s[^>]*)?>(.*?)</p>", options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return nil }
        let paragraphs = expression.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            Range(match.range, in: html).flatMap { range in Range(match.range(at: 1), in: html).map { (range: range, words: words(PlainText.from(html: String(html[$0])))) } }
        }
        guard paragraphs.count >= lines.count else { return nil }
        // The last one: the same words may be in the text too.
        for start in (0...(paragraphs.count - lines.count)).reversed() {
            let part = paragraphs[start..<(start + lines.count)]
            guard zip(part, lines).allSatisfy({ $0.words == $1 }),
                  zip(part, part.dropFirst()).allSatisfy({ html[$0.range.upperBound..<$1.range.lowerBound].allSatisfy(\.isWhitespace) }),
                  isTopLevel(part.first!.range.lowerBound, in: html) else { continue }
            let range = part.first!.range.lowerBound..<part.last!.range.upperBound
            return html[..<range.lowerBound] + "\(marker)>\(html[range])</div>" + html[range.upperBound...]
        }
        return nil
    }

    /// Not inside a list or a quote.
    private static func isTopLevel(_ position: String.Index, in html: String) -> Bool {
        let before = html[..<position].lowercased()
        return ["blockquote", "ul", "ol", "div", "table"].allSatisfy { tag in
            before.components(separatedBy: "<\(tag)>").count + before.components(separatedBy: "<\(tag) ").count - 1 == before.components(separatedBy: "</\(tag)>").count
        }
    }

    /// They say the same, whatever the server and the sanitizer have done to the tags.
    public static func isSame(_ a: String, _ b: String) -> Bool {
        words(PlainText.from(html: a)) == words(PlainText.from(html: b)) && imageCount(a) == imageCount(b)
    }

    /// Nothing has been written in the message apart from the signature it was opened with.
    /// - Parameter signature: HTML.
    public static func isAlone(_ signature: String, in html: String) -> Bool {
        isSame(html, signature)
    }

    /// The same for a signature kept as plain text by earlier versions.
    public static func isAlone(plain signature: String, in html: String) -> Bool {
        words(PlainText.from(html: html)) == words(signature) && imageCount(html) == 0
    }

    private static func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
    private static func imageCount(_ html: String) -> Int { html.lowercased().components(separatedBy: "<img").count - 1 }
}
