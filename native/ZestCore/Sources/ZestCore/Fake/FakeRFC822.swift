import Foundation

// Builds a valid RFC 822 / MIME message from a FakeMessage. Needed only by FakeBackend: real backends return
// the raw message from the server.

enum FakeRFC822 {
    /// `messageID == nil` means a Message-ID made from the message's number in the data set.
    static func build(_ message: FakeMessage, messageID: String? = nil, references: [String]) -> Data {
        var lines = message.headerLines
        lines.append("Message-ID: <\(messageID ?? message.rfcMessageID)>")
        lines.append("Date: \(rfc5322Date(message.date))")
        lines.append(header("From", addressList([message.from])))
        if !message.to.isEmpty { lines.append(header("To", addressList(message.to))) }
        if !message.cc.isEmpty { lines.append(header("Cc", addressList(message.cc))) }
        lines.append(header("Subject", encodeWordIfNeeded(message.subject)))
        if let parent = references.last {
            lines.append("In-Reply-To: <\(parent)>")
            lines.append("References: " + references.map { "<\($0)>" }.joined(separator: " "))
        }
        lines.append("MIME-Version: 1.0")

        let body = bodyPart(message)
        let part: Part
        if message.attachments.isEmpty {
            part = body
        } else {
            let boundary = "=_zestmail_\(message.key)_mixed"
            var children = [body]
            for attachment in message.attachments { children.append(attachmentPart(attachment)) }
            part = multipart("mixed", boundary: boundary, children)
        }
        lines.append(contentsOf: part.headers)
        lines.append("")
        lines.append(contentsOf: part.body)
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    // MARK: - Parts

    private struct Part {
        var headers: [String]
        var body: [String]
    }

    private static func bodyPart(_ message: FakeMessage) -> Part {
        let text = textPart(message.text, subtype: "plain")
        guard let html = message.html else { return text }
        return multipart("alternative", boundary: "=_zestmail_\(message.key)_alt",
                         [text, textPart(html, subtype: "html")])
    }

    private static func textPart(_ content: String, subtype: String) -> Part {
        Part(headers: ["Content-Type: text/\(subtype); charset=utf-8",
                       "Content-Transfer-Encoding: base64"],
             body: base64Lines(Data(content.utf8)))
    }

    private static func attachmentPart(_ attachment: FakeAttachment) -> Part {
        let name = parameter("name", attachment.filename)
        let filename = parameter("filename", attachment.filename)
        return Part(headers: ["Content-Type: \(attachment.mimeType); \(name)",
                              "Content-Disposition: attachment; \(filename)",
                              "Content-Transfer-Encoding: base64"],
                    body: base64Lines(attachment.data))
    }

    private static func multipart(_ subtype: String, boundary: String, _ children: [Part]) -> Part {
        var body: [String] = []
        for child in children {
            body.append("--\(boundary)")
            body.append(contentsOf: child.headers)
            body.append("")
            body.append(contentsOf: child.body)
        }
        body.append("--\(boundary)--")
        return Part(headers: ["Content-Type: multipart/\(subtype); boundary=\"\(boundary)\""], body: body)
    }

    // MARK: - Encoding

    static func base64Lines(_ data: Data) -> [String] {
        let encoded = data.base64EncodedString()
        var lines: [String] = []
        var index = encoded.startIndex
        while index < encoded.endIndex {
            let end = encoded.index(index, offsetBy: 76, limitedBy: encoded.endIndex) ?? encoded.endIndex
            lines.append(String(encoded[index..<end]))
            index = end
        }
        return lines
    }

    private static func header(_ name: String, _ value: String) -> String { "\(name): \(value)" }

    private static func isPlainASCII(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 0x20 && $0.value < 0x7F }
    }

    /// RFC 2047: =?UTF-8?B?...?=, each word at most 75 characters, words separated by a line break.
    static func encodeWordIfNeeded(_ value: String) -> String {
        if isPlainASCII(value) { return value }
        var words: [String] = []
        var chunk = Data()
        for character in value {
            let bytes = Data(String(character).utf8)
            // 45 bytes give 60 base64 characters, exactly within 75 together with the wrapping.
            if chunk.count + bytes.count > 45 {
                words.append("=?UTF-8?B?\(chunk.base64EncodedString())?=")
                chunk = Data()
            }
            chunk.append(bytes)
        }
        if !chunk.isEmpty { words.append("=?UTF-8?B?\(chunk.base64EncodedString())?=") }
        return words.joined(separator: "\r\n ")
    }

    private static func addressList(_ addresses: [EmailAddress]) -> String {
        addresses.map(address).joined(separator: ",\r\n ")
    }

    private static func address(_ address: EmailAddress) -> String {
        guard let name = address.name, !name.isEmpty else { return address.email }
        if !isPlainASCII(name) { return "\(encodeWordIfNeeded(name)) <\(address.email)>" }
        let specials = CharacterSet(charactersIn: "()<>[]:;@\\,.\"'")
        if name.unicodeScalars.contains(where: specials.contains) {
            let escaped = name.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\" <\(address.email)>"
        }
        return "\(name) <\(address.email)>"
    }

    /// A header parameter: quoted ASCII, otherwise RFC 2231 (name*=utf-8''...).
    private static func parameter(_ key: String, _ value: String) -> String {
        if isPlainASCII(value) && !value.contains("\"") && !value.contains("\\") {
            return "\(key)=\"\(value)\""
        }
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(0x80)))
        allowed.insert(charactersIn: "!#$&+-.^_`|~")
        let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        return "\(key)*=utf-8''\(encoded)"
    }

    static func rfc5322Date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }
}
