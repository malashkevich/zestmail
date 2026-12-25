import Foundation
import ZestCore
import ZestMime

enum ImapMapping {
    /// How much of the text to read for a preview.
    static let previewBytes = 2048

    /// The date the list is ordered by: when it was sent, but not later than it arrived. Migrated mail has a wrong
    /// arrival date, and senders have wrong clocks.
    static func date(sent: Date?, received: Date?) -> Date {
        guard let received else { return sent ?? Date(timeIntervalSince1970: 0) }
        return sent.map { min($0, received) } ?? received
    }

    static func header(_ message: ImapMessage, folder: String, validity: UInt32, preview: String) -> RemoteHeader {
        func addresses(_ list: [ImapMessage.Address]) -> [EmailAddress] {
            list.filter { !$0.email.isEmpty }.map { EmailAddress(name: $0.name?.isEmpty == false ? $0.name : nil, email: $0.email) }
        }
        var header = RemoteHeader(
            id: ImapMessageKey(folder: folder, validity: validity, uid: message.uid).id,
            mailboxes: [RemoteMailboxID(folder)],
            rfcMessageID: message.messageID.flatMap { messageIDs($0).first },
            inReplyTo: message.inReplyTo.flatMap { messageIDs($0).first },
            references: message.references.map(messageIDs) ?? [],
            from: addresses(message.from), to: addresses(message.to), cc: addresses(message.cc),
            subject: message.subject, preview: preview,
            // Whole seconds, exactly as in `FolderIndex`
            date: Date(timeIntervalSince1970: date(sent: message.sent, received: message.received).timeIntervalSince1970.rounded(.down)),
            size: message.size,
            hasAttachments: message.parts.contains { $0.isAttachment }, list: message.list)
        apply(message.flags, to: &header)
        return header
    }

    static func apply(_ flags: Set<ImapFlag>, to header: inout RemoteHeader) {
        header.isRead = flags.contains(.seen); header.isFlagged = flags.contains(.flagged)
        header.isAnswered = flags.contains(.answered); header.isDraft = flags.contains(.draft)
    }

    /// The contents of the angle brackets, or the whole text if there are none.
    static func messageIDs(_ text: String) -> [String] {
        let bracketed = text.matches(of: /<([^<>\s]+)>/).map { String($0.output.1) }
        if !bracketed.isEmpty { return bracketed }
        return text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    // MARK: - Preview

    /// The part to build the preview from: the first text one, otherwise HTML.
    static func previewPart(_ message: ImapMessage) -> ImapMessage.Part? {
        let texts = message.parts.filter { !$0.isAttachment && !$0.hasFilename }
        return texts.first { $0.type == "text/plain" && $0.size != 0 } ?? texts.first { $0.type == "text/html" }
    }

    /// The parser does the decoding: the beginning of the part is given to it as a small message.
    static func preview(_ beginning: Data, of part: ImapMessage.Part) -> String {
        var bytes = beginning
        if part.encoding?.lowercased() == "base64" {
            // A cut group of four would spoil the end
            bytes = bytes.filter { $0 > 0x20 }
            bytes = bytes.prefix(bytes.count & ~3)
        }
        // Values from the server go into a header
        func clean(_ value: String) -> String { value.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./+:".contains($0)) } }
        var raw = "MIME-Version: 1.0\r\nContent-Type: \(part.type == "text/html" ? "text/html" : "text/plain")"
        if let charset = part.charset.map(clean), !charset.isEmpty { raw += "; charset=\"\(charset)\"" }
        raw += "\r\n"
        if let encoding = part.encoding.map(clean), !encoding.isEmpty { raw += "Content-Transfer-Encoding: \(encoding)\r\n" }
        guard let parsed = try? MimeParser.parse(Data(raw.utf8) + Data("\r\n".utf8) + bytes) else { return "" }
        // The last character can be cut in half
        return parsed.previewText().trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFD}"))
    }
}
