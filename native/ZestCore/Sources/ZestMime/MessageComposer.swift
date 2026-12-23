import Foundation

// Building an outgoing message: content → RFC 822. One for all backends, the counterpart of MimeParser.
//
// Structure: mixed( related( alternative(text, html), images ), attachments ). Unneeded levels are not created.
// All texts are UTF-8 in base64: lines of at most 78 characters, no 8-bit data, any server will pass it through
// as is.

/// A message ready to be built.
public struct OutgoingMessage: Sendable {
    public struct Attachment: Sendable {
        public var filename: String
        public var mimeType: String
        public var data: Data
        public init(filename: String, mimeType: String, data: Data) {
            self.filename = filename; self.mimeType = mimeType; self.data = data
        }
    }

    public var from: ParsedAddress
    public var to: [ParsedAddress] = []
    public var cc: [ParsedAddress] = []
    /// Written into the header: the server learns the recipients from it, and a draft remembers the hidden
    /// ones. The backend removes it.
    public var bcc: [ParsedAddress] = []
    public var subject = ""
    /// An HTML fragment. data: images become inline parts of the message.
    public var html = ""
    public var date = Date()
    /// Without angle brackets, like `inReplyTo` and `references`.
    public var messageID: String
    public var inReplyTo: String?
    public var references: [String] = []
    /// Additional headers, ASCII only.
    public var extraHeaders: [(name: String, value: String)] = []
    public var attachments: [Attachment] = []

    public init(from: ParsedAddress, messageID: String) { self.from = from; self.messageID = messageID }
}

public enum MessageComposer {
    /// A new `Message-ID` in the sender's domain, without angle brackets.
    public static func newMessageID(for email: String) -> String {
        let domain = email.split(separator: "@").last.map(String.init) ?? ""
        let safe = !domain.isEmpty && domain.utf8.allSatisfy { isAlphanumeric($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") }
        return "\(UUID().uuidString.lowercased())@\(safe ? domain : "zestmail.invalid")"
    }

    public static func compose(_ message: OutgoingMessage) -> Data {
        var headers = Headers()
        headers.add("Date", dateFormatter.string(from: message.date))
        headers.add("From", folded: [address(message.from)])
        if !message.to.isEmpty { headers.add("To", folded: message.to.map(address), separator: ",") }
        if !message.cc.isEmpty { headers.add("Cc", folded: message.cc.map(address), separator: ",") }
        if !message.bcc.isEmpty { headers.add("Bcc", folded: message.bcc.map(address), separator: ",") }
        headers.add("Subject", folded: unstructured(message.subject))
        headers.add("Message-ID", "<\(token(message.messageID))>")
        if let parent = message.inReplyTo, !token(parent).isEmpty { headers.add("In-Reply-To", "<\(token(parent))>") }
        let references = message.references.map(token).filter { !$0.isEmpty }
        if !references.isEmpty { headers.add("References", folded: references.map { "<\($0)>" }) }
        for (name, value) in message.extraHeaders { headers.add(name, singleLine(value)) }
        headers.add("MIME-Version", "1.0")

        let (html, images) = extractImages(message.html, domain: message.messageID)
        let document = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body>\(html)</body></html>"
        var body = multipart("alternative", [text(PlainText.from(html: html), subtype: "plain"), text(document, subtype: "html")])
        if !images.isEmpty { body = multipart("related", [body] + images) }
        if !message.attachments.isEmpty { body = multipart("mixed", [body] + message.attachments.map(attachment)) }

        var data = Data(headers.text.utf8)
        data.append(body)
        return data
    }

    // MARK: - Parts

    /// A part together with its headers.
    private static func multipart(_ subtype: String, _ parts: [Data]) -> Data {
        // The "=" in the boundary never occurs at the start of a base64 line, and all our content is base64.
        let boundary = "=_zest_\(UUID().uuidString)"
        var data = Data("Content-Type: multipart/\(subtype);\r\n boundary=\"\(boundary)\"\r\n\r\n".utf8)
        for part in parts {
            data.append(Data("--\(boundary)\r\n".utf8))
            data.append(part)
            data.append(Data("\r\n".utf8))
        }
        data.append(Data("--\(boundary)--\r\n".utf8))
        return data
    }

    private static func text(_ value: String, subtype: String) -> Data {
        // The canonical form of text uses CRLF line breaks.
        let lines = value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        return Data("Content-Type: text/\(subtype); charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n".utf8)
            + base64(Data(lines.utf8))
    }

    private static func attachment(_ attachment: OutgoingMessage.Attachment) -> Data {
        let name = singleLine(attachment.filename).isEmpty ? "attachment" : singleLine(attachment.filename)
        var head = "Content-Type: \(mimeType(attachment.mimeType))"
        if isPlain(name) {
            head += ";\r\n name=\(quoted(name))\r\nContent-Disposition: attachment;\r\n filename=\(quoted(name))"
        } else {
            // The name appears twice: per RFC 2231 and, for old programs, as encoded words.
            head += ";\r\n name=\"\(encodedWords(name).joined(separator: "\r\n "))\""
            head += "\r\nContent-Disposition: attachment;\r\n filename*=UTF-8''\(percentEncoded(name))"
        }
        return Data((head + "\r\nContent-Transfer-Encoding: base64\r\n\r\n").utf8) + base64(attachment.data)
    }

    private static func base64(_ data: Data) -> Data {
        data.base64EncodedData(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
    }

    private static func mimeType(_ value: String) -> String {
        let parts = value.lowercased().split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { isAlphanumeric($0) || "!#$&-^_.+".utf8.contains($0) }
        }) else { return "application/octet-stream" }
        // Composite types must not be encoded in base64 (RFC 2046), and an attachment must arrive byte for
        // byte.
        return parts[0] == "message" || parts[0] == "multipart" ? "application/octet-stream" : value.lowercased()
    }

    // MARK: - Images

    /// Mail programs don't show `src="data:image/…;base64,…"` images: move them into parts with a Content-ID.
    private static func extractImages(_ html: String, domain: String) -> (html: String, parts: [Data]) {
        var out = "", parts: [Data] = [], known: [Substring: String] = [:]
        var rest = html[...]
        while let start = rest.range(of: #"src=["']data:image/"#, options: [.regularExpression, .caseInsensitive]) {
            let quoteIndex = rest.index(start.lowerBound, offsetBy: 4)
            let valueStart = rest.index(after: quoteIndex)
            guard let end = rest[valueStart...].firstIndex(of: rest[quoteIndex]) else { break }
            let url = rest[valueStart..<end]
            out += rest[..<valueStart]
            if let cid = known[url] {
                out += "cid:\(cid)"
            } else if let comma = url.firstIndex(of: ","), url[..<comma].lowercased().hasSuffix(";base64"),
                      let data = Data(base64Encoded: String(url[url.index(after: comma)...]), options: .ignoreUnknownCharacters) {
                let type = mimeType(url[..<comma].dropFirst(5).prefix { $0 != ";" }.lowercased())
                let cid = newMessageID(for: domain)
                let ext = type.dropFirst(6).prefix { $0 != "+" }
                let name = "image-\(parts.count + 1).\(ext == "jpeg" ? "jpg" : ext)"
                parts.append(Data("""
                    Content-Type: \(type); name=\(quoted(name))\r
                    Content-ID: <\(cid)>\r
                    Content-Disposition: inline; filename=\(quoted(name))\r
                    Content-Transfer-Encoding: base64\r
                    \r

                    """.utf8) + base64(data))
                known[url] = cid
                out += "cid:\(cid)"
            } else {
                out += url
            }
            rest = rest[end...]
        }
        return (out + rest, parts)
    }

    // MARK: - Headers

    private struct Headers {
        var text = ""

        mutating func add(_ name: String, _ value: String) { text += "\(name): \(value)\r\n" }

        /// Pieces wrap to a new line when the current one is longer than 76 characters.
        mutating func add(_ name: String, folded pieces: [String], separator: String = "") {
            var line = "\(name):"
            for (index, piece) in pieces.enumerated() {
                let item = piece + (index < pieces.count - 1 ? separator : "")
                if line.utf8.count + item.utf8.count + 1 > 76, index > 0 {
                    text += line + "\r\n"
                    line = ""
                }
                line += " " + item
            }
            text += line + "\r\n"
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter
    }()

    private static func address(_ address: ParsedAddress) -> String {
        // The address is not encoded: everything that could break out of the brackets or the line is dropped.
        let email = String(address.email.unicodeScalars.filter { $0.value > 0x20 && $0.value != 0x7F && !"<>,;\"".unicodeScalars.contains($0) }
            .map(Character.init))
        let name = singleLine(address.name ?? "")
        if name.isEmpty { return email }
        return "\(isPlain(name) ? quoted(name) : encodedWords(name).joined(separator: "\r\n ")) <\(email)>"
    }

    /// The subject: plain text wraps at words, everything else goes as encoded words.
    private static func unstructured(_ value: String) -> [String] {
        let value = singleLine(value)
        let words = value.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        // "=?" in plain text would be read as an encoded word; double spaces would be lost when wrapping.
        let isSimple = isPlain(value) && !value.contains("=?") && !words.contains { $0.utf8.count > 70 || $0.isEmpty }
        return isSimple || value.isEmpty ? words : encodedWords(value)
    }

    /// RFC 2047: words up to 75 characters, a character is not split between words.
    private static func encodedWords(_ value: String) -> [String] {
        var words: [String] = [], chunk = ""
        for character in value {
            if chunk.utf8.count + character.utf8.count > 45, !chunk.isEmpty {
                words.append(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        words.append(chunk)
        return words.map { "=?UTF-8?B?\(Data($0.utf8).base64EncodedString())?=" }
    }

    /// Line breaks and control characters inside a value would forge a header.
    private static func singleLine(_ value: String) -> String { MimeParsing.cleanHeaderText(value) }

    /// A message identifier: without spaces, brackets and control characters.
    private static func token(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0.value > 0x20 && $0.value < 0x7F && $0 != "<" && $0 != ">" }.map(Character.init))
    }

    private static func isPlain(_ value: String) -> Bool { value.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F } }

    private static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    private static func percentEncoded(_ value: String) -> String {
        value.utf8.map { isAlphanumeric($0) || "-._~".utf8.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
    }
}

/// The user's message and the quote below it. The quote is marked with a class that mail programs understand
/// (they collapse it) and by which we find it ourselves when the draft is opened again.
public enum MessageQuote {
    private static let marker = "<div class=\"gmail_quote\""

    /// - Parameters:
    ///   - intro: the line above the quote ("On …, … wrote:"), plain text.
    ///   - indented: a reply has an indent and a bar, a forward does not.
    public static func wrap(_ content: String, intro: String, indented: Bool) -> String {
        let lines = intro.split(separator: "\n", omittingEmptySubsequences: false).map { HtmlSanitizer.escapeText(String($0)) }
        let body = indented
            ? "<blockquote class=\"gmail_quote\" style=\"margin:0 0 0 0.8ex;border-left:1px solid #ccc;padding-left:1ex\">\(content)</blockquote>"
            : "<br>\(content)"
        return "\(marker)><div>\(lines.joined(separator: "<br>"))</div>\(body)</div>"
    }

    /// Splits a draft's HTML into the user's text and the quote (from the first marker to the end).
    public static func split(_ html: String) -> (body: String, quote: String?) {
        guard let range = html.range(of: marker) else { return (html, nil) }
        return (String(html[..<range.lowerBound]), String(html[range.lowerBound...]))
    }

    /// The editor's text in the form in which it is sent: paragraphs line under line, an empty paragraph is an
    /// empty line.
    public static func outgoing(body: String, quote: String?) -> String {
        let body = body.replacingOccurrences(of: "<p></p>", with: "<p><br></p>")
            .replacingOccurrences(of: "<p>", with: "<p style=\"margin:0\">")
        guard let quote, !quote.isEmpty else { return body }
        return "\(body)<br>\(quote)"
    }
}
