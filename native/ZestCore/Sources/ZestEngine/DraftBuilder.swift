import Foundation
import ZestCore
import ZestMime
import ZestStore

public enum ReplyKind: Sendable { case reply, replyAll, forward }

/// From a message to a draft, from a draft to a message. Pure functions.
enum DraftBuilder {
    static func content(_ kind: ReplyKind, to message: ParsedMessage, threadID: ThreadID?, own addresses: Set<String>) -> DraftContent {
        let from = message.from.map(address)
        let author = from.map(formatted).joined(separator: ", ")
        let date = message.date.map(fullDate) ?? ""
        let quotable = MessageRenderer.quotableHTML(message)
        if kind == .forward {
            var intro = "---------- Forwarded message ----------\nFrom: \(author)\nDate: \(date)\nSubject: \(message.subject)"
            if !message.to.isEmpty { intro += "\nTo: \(message.to.map(address).map(formatted).joined(separator: ", "))" }
            if !message.cc.isEmpty { intro += "\nCc: \(message.cc.map(address).map(formatted).joined(separator: ", "))" }
            return DraftContent(kind: .forward, subject: prefixed("Fwd", message.subject),
                                quote: MessageQuote.wrap(quotable, intro: intro, indented: false))
        }

        // The user may write from several addresses.
        let own = Set(addresses.map(key))
        let isOwn = message.from.contains { own.contains(key($0.email)) }
        // A reply to one's own message continues the conversation with those it was sent to.
        let to = isOwn && !message.to.isEmpty ? message.to : message.replyTo.isEmpty ? message.from : message.replyTo
        let cc = kind == .replyAll ? (isOwn ? message.cc : message.to + message.cc) : []
        var seen: Set<String> = []
        let primary = to.map(address).filter { seen.insert(key($0.email)).inserted }
        seen.formUnion(own)
        let copies = cc.map(address).filter { seen.insert(key($0.email)).inserted }

        // References: the whole previous thread and the message itself (RFC 5322, 3.6.4). Without References,
        // In-Reply-To will do.
        var references = message.references.isEmpty ? [message.inReplyTo].compactMap { $0 } : message.references
        if let id = message.messageID, references.last != id { references.append(id) }
        return DraftContent(kind: .reply, to: primary, cc: copies, subject: prefixed("Re", message.subject),
                            quote: MessageQuote.wrap(quotable, intro: "On \(date), \(author) wrote:", indented: true),
                            inReplyTo: message.messageID, references: references, threadID: threadID)
    }

    /// A draft from the server, possibly started in another program.
    static func content(draft message: ParsedMessage, threadID: ThreadID?) -> DraftContent {
        let (body, quote) = MessageQuote.split(MessageRenderer.quotableHTML(message))
        return DraftContent(kind: message.inReplyTo == nil ? .new : .reply, to: message.to.map(address), cc: message.cc.map(address),
                            bcc: message.bcc.map(address), subject: message.subject, html: body, quote: quote,
                            inReplyTo: message.inReplyTo, references: message.references,
                            threadID: message.inReplyTo == nil ? nil : threadID)
    }

    /// An image that is already in the HTML through cid:. Everything else is an attachment, even if it is
    /// called inline.
    static func isEmbedded(_ part: ParsedAttachment, in message: ParsedMessage) -> Bool {
        guard let id = part.contentID, let html = message.html else { return false }
        return html.contains("cid:\(id)") || html.contains("cid:\(id.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? id)")
    }

    /// The addresses that tell which of the user's identities a message was for: a message the user wrote is continued from
    /// the same address, one that came to them is answered from the address it came to.
    static func addressed(_ message: ParsedMessage, own: Set<String>) -> [EmailAddress] {
        let own = Set(own.map(key))
        let isOwn = message.from.contains { own.contains(key($0.email)) }
        return (isOwn ? message.from + message.to + message.cc : message.to + message.cc).map(address)
    }

    static func outgoing(_ draft: DraftItem, from: ParsedAddress, replyTo: String? = nil, messageID: String) throws -> OutgoingMessage {
        let content = draft.content
        func parsed(_ list: [EmailAddress]) -> [ParsedAddress] { list.map { ParsedAddress(name: $0.name, email: $0.email) } }
        var message = OutgoingMessage(from: from, messageID: messageID)
        message.to = parsed(content.to)
        message.cc = parsed(content.cc)
        message.bcc = parsed(content.bcc)
        message.subject = content.subject
        message.html = MessageQuote.outgoing(body: content.html, quote: content.quote)
        message.inReplyTo = content.inReplyTo
        message.references = content.references
        message.extraHeaders = [(OutgoingHeader.id, "<\(messageID)>")]
        // It is only an address, and a header must be ASCII without line breaks.
        if let replyTo, EmailAddress(email: replyTo).isValid, replyTo.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) {
            message.extraHeaders.append(("Reply-To", "<\(replyTo)>"))
        }
        message.attachments = try draft.attachments.map {
            .init(filename: $0.filename, mimeType: $0.mimeType, data: try Data(contentsOf: $0.fileURL))
        }
        return message
    }

    static func prefixed(_ prefix: String, _ subject: String) -> String {
        let subject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return subject.lowercased().hasPrefix("\(prefix.lowercased()):") ? subject : "\(prefix): \(subject)"
    }

    private static func key(_ email: String) -> String { email.trimmingCharacters(in: .whitespaces).lowercased() }
    private static func address(_ address: ParsedAddress) -> EmailAddress { EmailAddress(name: address.name, email: address.email) }
    private static func formatted(_ address: EmailAddress) -> String {
        if let name = address.name, !name.isEmpty { "\(name) <\(address.email)>" } else { address.email }
    }

    private static func fullDate(_ date: Date) -> String {
        // The quote is in English, like the whole interface.
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Locale(identifier: "en_US")).weekday(.abbreviated))
    }
}

extension DraftContent {
    /// Nothing to save: a new message with nothing written in it. A signature the app put there does not count.
    public var isBlank: Bool {
        guard kind == .new, recipients.isEmpty, subject.allSatisfy(\.isWhitespace), (quote ?? "").isEmpty else { return false }
        return MessageSignature.isEmpty(html) || signatureHTML.map { MessageSignature.isAlone($0, in: html) } == true
            || signature.map { MessageSignature.isAlone(plain: $0, in: html) } == true
    }

    /// Finds the signature in the text when nothing else says which one it is: in a draft from the server, and in one of an
    /// earlier version.
    public func recognizingSignature(among signatures: [MailSignature]) -> DraftContent {
        guard signatureID == nil else { return self }
        var content = self
        if let signature, let marked = MessageSignature.marked(plain: signature, in: html) { content.html = marked }
        guard let found = MessageSignature.split(content.html)?.signature else { return content }
        // `signatureHTML` stays empty: it would make a draft with nothing else in it look blank, to be dropped from the server.
        content.signatureID = signatures.first { MessageSignature.isSame($0.html, found) }?.id
        return content
    }

    /// With the signature under the place for the text, above the quote. Only for a message nothing is written in yet,
    /// unless `underText`: then a message that has text (one made from a `mailto:` link) gets it under that text.
    func signed(_ signature: MailSignature?, underText: Bool = false) -> DraftContent {
        guard let signature, !MessageSignature.isEmpty(signature.html) else { return self }
        guard html.isEmpty || (underText && MessageSignature.split(html) == nil) else { return self }
        var content = self
        let body = MessageSignature.body(signature.html)
        // After written text one empty line is enough: the line to write on is already there.
        content.html = html.isEmpty ? body : html + body.dropFirst("<p></p>".count)
        content.signatureID = signature.id
        content.signatureHTML = signature.html
        return content
    }
}
