import Foundation

/// The user's signature: plain text in the settings, paragraphs in the message.
public enum MessageSignature {
    /// nil: there is nothing but spaces in it. Every line is a paragraph, as if it was typed in the editor.
    public static func html(_ text: String) -> String? {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { "<p>\(HtmlSanitizer.escapeText(String($0)))</p>" }.joined()
    }

    /// The body of a message that has only the signature so far: a line to write on and an empty one above the signature.
    public static func body(_ text: String) -> String? { html(text).map { "<p></p><p></p>\($0)" } }

    /// Nothing has been written in the message apart from the signature it was opened with.
    public static func isAlone(_ signature: String, in html: String) -> Bool {
        func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
        return words(PlainText.from(html: html)) == words(signature)
    }
}
