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

    /// Nothing has been written in the message apart from the signature it was opened with.
    /// - Parameter signature: HTML.
    public static func isAlone(_ signature: String, in html: String) -> Bool {
        words(PlainText.from(html: html)) == words(PlainText.from(html: signature)) && imageCount(html) == imageCount(signature)
    }

    /// The same for a signature kept as plain text by earlier versions.
    public static func isAlone(plain signature: String, in html: String) -> Bool {
        words(PlainText.from(html: html)) == words(signature) && imageCount(html) == 0
    }

    private static func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
    private static func imageCount(_ html: String) -> Int { html.lowercased().components(separatedBy: "<img").count - 1 }
}
