import Foundation
import MimeFoundation
import UniformTypeIdentifiers

// Message parsing on top of MimeFoundation: headers, choosing the body, attachments. Part identifiers are paths
// in the MIME tree, as in IMAP: "1", "2", "2.1".

enum MimeParsing {
    static func parse(_ raw: Data) throws -> ParsedMessage {
        guard !raw.isEmpty else { throw MimeError.malformed("пустое письмо") }
        let message: MimeMessage
        do {
            message = try MimeMessage.load(MemoryStream([UInt8](raw), writable: false))
        } catch {
            throw MimeError.malformed(String(describing: error))
        }

        var collector = BodyCollector()
        if let body = message.body {
            collector.walk(body, path: body is Multipart ? "" : "1")
        }
        // Only an image the HTML really refers to counts as inline.
        let referenced = collector.html.map(referencedContentIDs) ?? []
        let attachments = collector.attachments.map { attachment -> ParsedAttachment in
            var copy = attachment
            if let cid = attachment.contentID?.lowercased(), referenced.contains(cid) {
                copy.isInline = true
            } else {
                copy.isInline = false
            }
            return copy
        }

        var parsed = ParsedMessage(
            subject: message.subject.map(cleanHeaderText) ?? "",
            from: addresses(message.from),
            to: addresses(message.to),
            cc: addresses(message.cc),
            date: message.date?.date,
            messageID: nonEmpty(message.messageId),
            inReplyTo: nonEmpty(message.inReplyTo),
            references: Array(message.references),
            html: collector.html,
            text: collector.text,
            attachments: attachments)
        parsed.bcc = addresses(message.bcc)
        parsed.replyTo = addresses(message.replyTo)
        parsed.calendar = collector.calendar ?? collector.calendarFile
        parsed.unsubscribe = ListUnsubscribe(MessageHeaders(raw: raw))
        return parsed
    }

    // MARK: - Headers

    static func addresses(_ list: InternetAddressList) -> [ParsedAddress] {
        list.mailboxes.compactMap { mailbox in
            let email = mailbox.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !email.isEmpty else { return nil }
            let name = mailbox.name.map(cleanHeaderText).flatMap(nonEmpty)
            return ParsedAddress(name: name, email: email)
        }
    }

    /// RFC 2047 encoded words, as in a header.
    static func decodedWords(_ value: String) -> String {
        let line = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        let message = try? MimeMessage.load(MemoryStream([UInt8]("Subject: \(line)\r\n\r\n".utf8), writable: false))
        return message?.subject ?? value
    }

    /// Line breaks inside a header (leftovers of folding) and control characters become spaces.
    static func cleanHeaderText(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        var lastWasSpace = false
        for scalar in value.unicodeScalars {
            let isSpace = scalar.value < 0x20 || scalar.value == 0x7F || scalar == " "
            if isSpace {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(scalar)
                lastWasSpace = false
            }
        }
        return String(out).trimmingCharacters(in: .whitespaces)
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return value
    }

    /// All cid: values the HTML mentions (lowercase, with %XX decoded).
    static func referencedContentIDs(in html: String) -> Set<String> {
        var result = Set<String>()
        let lower = html.lowercased()
        var search = lower.startIndex
        while let range = lower.range(of: "cid:", range: search..<lower.endIndex) {
            var end = range.upperBound
            while end < lower.endIndex, !"\"' \t\r\n)>".contains(lower[end]) {
                end = lower.index(after: end)
            }
            let cid = String(lower[range.upperBound..<end])
            if !cid.isEmpty {
                result.insert(cid)
                result.insert(cid.removingPercentEncoding ?? cid)
            }
            search = end
        }
        return result
    }
}

/// Walks the MIME tree and sorts the parts into the body and attachments.
private struct BodyCollector {
    var html: String?
    var text: String?
    var attachments: [ParsedAttachment] = []
    /// The iCalendar part of the body, and the one attached as a file: often a copy of the first without the method.
    var calendar: String?
    var calendarFile: String?

    mutating func walk(_ entity: MimeEntity, path: String) {
        switch entity {
        case let multipart as Multipart:
            walkMultipart(multipart, path: path)
        case let messagePart as MessagePart:
            addAttachedMessage(messagePart, path: path)
        case let part as MimePart:
            addLeaf(part, path: path)
        default:
            break
        }
    }

    private static func childPath(_ parent: String, _ index: Int) -> String {
        parent.isEmpty ? "\(index + 1)" : "\(parent).\(index + 1)"
    }

    private mutating func walkMultipart(_ multipart: Multipart, path: String) {
        let subtype = multipart.contentType.mediaSubtype.lowercased()
        let children = Array(multipart)
        switch subtype {
        case "alternative":
            walkAlternative(children, path: path)
        case "related":
            // The root is the part named by the start parameter, otherwise the first one. The rest are
            // resources for the HTML.
            let start = multipart.contentType.parameters["start"].map(Self.stripAngles)
            let rootIndex = start.flatMap { id in
                children.firstIndex { $0.contentId?.caseInsensitiveCompare(id) == .orderedSame }
            } ?? 0
            for (index, child) in children.enumerated() {
                let childPath = Self.childPath(path, index)
                if index == rootIndex {
                    walk(child, path: childPath)
                } else if let part = child as? MimePart, !(child is Multipart) {
                    addAttachment(part, path: childPath)
                } else {
                    walk(child, path: childPath)
                }
            }
        case "signed":
            // A signature is not shown as an attachment: it is a service part.
            for (index, child) in children.enumerated() {
                if index > 0, Self.isSignature(child) { continue }
                walk(child, path: Self.childPath(path, index))
            }
        default:
            for (index, child) in children.enumerated() {
                walk(child, path: Self.childPath(path, index))
            }
        }
    }

    /// Of the alternatives, take the last HTML and the last text one (RFC 2046: the best comes last).
    private mutating func walkAlternative(_ children: [MimeEntity], path: String) {
        var htmlIndex: Int?
        var textIndex: Int?
        for (index, child) in children.enumerated() {
            if Self.providesHTML(child) { htmlIndex = index }
            if Self.providesText(child) { textIndex = index }
        }
        for (index, child) in children.enumerated() {
            let childPath = Self.childPath(path, index)
            if index == htmlIndex || index == textIndex {
                var sub = BodyCollector()
                sub.walk(child, path: childPath)
                if index == htmlIndex, let value = sub.html { appendHTML(value) }
                if index == textIndex, let value = sub.text { appendText(value) }
                // Attachments from inside the chosen alternative (for example, related images) are kept.
                calendar = calendar ?? sub.calendar
                calendarFile = calendarFile ?? sub.calendarFile
                for attachment in sub.attachments where !attachments.contains(where: { $0.id == attachment.id }) {
                    attachments.append(attachment)
                }
            } else if let part = child as? MimePart {
                noteCalendar(part)
                // An unusual alternative: let it be available as a file.
                if !(child is TextPart) { walk(child, path: childPath) }
            }
        }
    }

    private static func providesHTML(_ entity: MimeEntity) -> Bool {
        if let text = entity as? TextPart { return text.isHtml && !isAttachmentPart(text) }
        if let multipart = entity as? Multipart { return multipart.contains(where: providesHTML) }
        return false
    }

    private static func providesText(_ entity: MimeEntity) -> Bool {
        if let text = entity as? TextPart { return text.isPlain && !isAttachmentPart(text) }
        if let multipart = entity as? Multipart { return multipart.contains(where: providesText) }
        return false
    }

    private static func isSignature(_ entity: MimeEntity) -> Bool {
        let type = entity.contentType.mimeType.lowercased()
        return type == "application/pkcs7-signature" || type == "application/x-pkcs7-signature"
            || type == "application/pgp-signature"
    }

    /// The part is an attachment, not the message text: an explicit attachment or it has a file name.
    private static func isAttachmentPart(_ part: MimePart) -> Bool {
        if part.contentDisposition?.isAttachment == true { return true }
        if let name = part.fileName, !name.isEmpty { return true }
        return false
    }

    private mutating func addLeaf(_ part: MimePart, path: String) {
        if let text = part as? TextPart, !Self.isAttachmentPart(text) {
            if text.isHtml {
                appendHTML(text.text ?? "")
                return
            }
            if text.isPlain {
                appendText(Self.plainText(text))
                return
            }
        }
        addAttachment(part, path: path)
    }

    private static func plainText(_ part: TextPart) -> String {
        let value = part.text ?? ""
        guard part.isFlowed else { return value }
        let converter = FlowedToText()
        converter.deleteSpace = part.contentType.parameters["delsp"]?.lowercased() == "yes"
        return converter.convert(value)
    }

    private mutating func appendHTML(_ value: String) {
        if let existing = html {
            html = existing + "\n" + value
        } else {
            html = value
        }
    }

    private mutating func appendText(_ value: String) {
        if let existing = text {
            text = existing + "\n" + value
        } else {
            text = value
        }
    }

    /// A calendar export of a whole year is not an invitation.
    private static let maxCalendarSize = 1_000_000

    private mutating func noteCalendar(_ part: MimePart) {
        let type = part.contentType.mimeType.lowercased()
        guard ["text/calendar", "application/ics"].contains(type) || part.fileName?.lowercased().hasSuffix(".ics") == true else { return }
        let isFile = type != "text/calendar" || Self.isAttachmentPart(part)
        guard (isFile ? calendarFile : calendar) == nil else { return }
        let text = (part as? TextPart)?.text ?? String(decoding: Self.decodedData(part), as: UTF8.self)
        guard text.utf8.count <= Self.maxCalendarSize, text.range(of: "BEGIN:VCALENDAR", options: .caseInsensitive) != nil else { return }
        if isFile { calendarFile = text } else { calendar = text }
    }

    private mutating func addAttachment(_ part: MimePart, path: String) {
        noteCalendar(part)
        let data = Self.decodedData(part)
        let mimeType = part.contentType.mimeType.lowercased()
        let filename = Self.cleanFilename(part.fileName) ?? Self.fallbackFilename(path: path, mimeType: mimeType)
        attachments.append(ParsedAttachment(
            id: path, filename: filename, mimeType: mimeType,
            contentID: part.contentId.map(Self.stripAngles).flatMap(MimeParsing.nonEmpty),
            isInline: false, data: data))
    }

    /// An attached message is one .eml attachment, we don't look inside.
    private mutating func addAttachedMessage(_ part: MessagePart, path: String) {
        var data = Data()
        if let inner = part.message {
            let stream = MemoryStream()
            var options = FormatOptions.default
            options.newLineFormat = .dos
            if (try? inner.writeTo(options, stream)) != nil {
                data = Data(stream.toByteArray())
            }
        }
        var name = Self.cleanFilename(part.contentDisposition?.fileName ?? part.contentType.name)
        if name == nil, let subject = part.message?.subject {
            name = Self.cleanFilename(MimeParsing.cleanHeaderText(subject))
        }
        var filename = name ?? "message-\(path)"
        if !filename.lowercased().hasSuffix(".eml") { filename += ".eml" }
        attachments.append(ParsedAttachment(
            id: path, filename: filename, mimeType: "message/rfc822",
            contentID: part.contentId.map(Self.stripAngles).flatMap(MimeParsing.nonEmpty),
            isInline: false, data: data))
    }

    private static func decodedData(_ part: MimePart) -> Data {
        guard let content = part.content else { return Data() }
        let stream = MemoryStream()
        do {
            try content.decodeTo(stream)
        } catch {
            return Data()
        }
        return Data(stream.toByteArray())
    }

    static func stripAngles(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") { trimmed.removeFirst() }
        if trimmed.hasSuffix(">") { trimmed.removeLast() }
        return trimmed
    }

    /// The file name without a path and control characters: it will be shown and used for saving.
    private static func cleanFilename(_ value: String?) -> String? {
        guard let value else { return nil }
        var name = MimeParsing.cleanHeaderText(value)
        if let slash = name.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            name = String(name[name.index(after: slash)...])
        }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name == "." || name == ".." { return nil }
        return name
    }

    private static func fallbackFilename(path: String, mimeType: String) -> String {
        let base = "attachment-" + path.replacingOccurrences(of: ".", with: "-")
        if let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension {
            return base + "." + ext
        }
        return base
    }
}
