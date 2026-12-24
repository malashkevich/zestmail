import Foundation

// The module's public contract. The signatures are agreed with the app; don't change them without need.

public struct ParsedAddress: Hashable, Sendable {
    public var name: String?
    public var email: String
    public init(name: String? = nil, email: String) { self.name = name; self.email = email }
}

public struct ParsedAttachment: Hashable, Sendable, Identifiable {
    /// Stable within the message (for example, the part's path in the MIME tree: "2", "2.1").
    public var id: String
    public var filename: String
    public var mimeType: String
    /// Content-ID without angle brackets, if any.
    public var contentID: String?
    /// An image embedded in the HTML (cid: refers to it), not an attachment from the list.
    public var isInline: Bool
    public var data: Data

    public init(id: String, filename: String, mimeType: String, contentID: String? = nil,
                isInline: Bool = false, data: Data) {
        self.id = id; self.filename = filename; self.mimeType = mimeType
        self.contentID = contentID; self.isInline = isInline; self.data = data
    }
}

public struct ParsedMessage: Sendable {
    public var subject: String
    public var from: [ParsedAddress]
    public var to: [ParsedAddress]
    public var cc: [ParsedAddress]
    /// Occurs only in drafts and one's own sent messages.
    public var bcc: [ParsedAddress] = []
    /// Where replies are asked to go. Empty means reply to the sender.
    public var replyTo: [ParsedAddress] = []
    public var date: Date?
    public var messageID: String?
    public var inReplyTo: String?
    public var references: [String]
    /// The HTML body as in the message, NOT sanitized. Show only through `MessageRenderer`.
    public var html: String?
    public var text: String?
    /// All parts with data: both ordinary attachments and inline images. An attached message (message/rfc822)
    /// is one attachment with the .eml extension.
    public var attachments: [ParsedAttachment]
    /// The text of the iCalendar part, if the message has one: an invitation, an answer to one, or an attached event.
    /// Many senders put it among the alternatives of the body, where it is not an attachment.
    public var calendar: String?
    /// How to leave the mailing list the message came from; nil if it does not say.
    public var unsubscribe: ListUnsubscribe?

    public init(subject: String = "", from: [ParsedAddress] = [], to: [ParsedAddress] = [],
                cc: [ParsedAddress] = [], date: Date? = nil, messageID: String? = nil,
                inReplyTo: String? = nil, references: [String] = [], html: String? = nil,
                text: String? = nil, attachments: [ParsedAttachment] = []) {
        self.subject = subject; self.from = from; self.to = to; self.cc = cc; self.date = date
        self.messageID = messageID; self.inReplyTo = inReplyTo; self.references = references
        self.html = html; self.text = text; self.attachments = attachments
    }
}

public enum MimeError: Error, Sendable, Equatable {
    case malformed(String)
}

public enum MimeParser {
    /// Parses a raw RFC 822 message. Throws `MimeError.malformed` only if the message cannot be parsed at all
    /// (for example, empty data); malformed headers and parts don't prevent parsing. `messageID`, `inReplyTo`
    /// and `references` are without angle brackets.
    public static func parse(_ raw: Data) throws -> ParsedMessage {
        try MimeParsing.parse(raw)
    }
}

public struct RenderOptions: Sendable, Equatable {
    /// Allow loading remote images (http/https). Blocked by default.
    public var allowRemoteImages: Bool
    public var darkMode: Bool
    /// Shown above the message, for paper.
    public var header: PrintedHeader?
    public init(allowRemoteImages: Bool = false, darkMode: Bool = false, header: PrintedHeader? = nil) {
        self.allowRemoteImages = allowRemoteImages; self.darkMode = darkMode; self.header = header
    }
}

/// What the reader shows around a message, and a printed page would otherwise lack. Plain text.
public struct PrintedHeader: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public var label: String
        public var value: String
        public init(_ label: String, _ value: String) { self.label = label; self.value = value }
    }
    public var title: String
    public var lines: [Line]
    public init(title: String, lines: [Line]) { self.title = title; self.lines = lines }
}

public struct RenderedMessage: Sendable, Equatable {
    /// A complete HTML document for WKWebView: sanitized, cid: replaced with data:, with its own styles.
    public var html: String
    /// The message had remote images that are blocked.
    public var blockedRemoteImages: Bool
    /// Dark theme, but the message is drawn on white: its colors are meant for that.
    public var isOnPaper: Bool
    public init(html: String, blockedRemoteImages: Bool, isOnPaper: Bool = false) {
        self.html = html; self.blockedRemoteImages = blockedRemoteImages; self.isOnPaper = isOnPaper
    }
}

public enum MessageRenderer {
    /// The message and, apart from it, the copy of the previous messages at its end; nil if there is none.
    /// - Parameter followsEarlier: there are earlier messages in the thread. Then "Fw:" is only how the author
    ///   answered, and what is below was there already. Otherwise the forwarded text is what the message is about.
    public static func renderParts(_ message: ParsedMessage, options: RenderOptions = .init(),
                                   followsEarlier: Bool = false) -> (message: RenderedMessage, quote: RenderedMessage?) {
        guard let parts = QuoteFolding.split(message, followsEarlier: followsEarlier) else { return (render(message, options: options), nil) }
        return (render(parts.reply, options: options), render(parts.quote, options: options))
    }

    /// Prepares a message for display. If there is no HTML, wraps the text (with escaping and links).
    public static func render(_ message: ParsedMessage, options: RenderOptions = .init()) -> RenderedMessage {
        DocumentBuilder.render(message, options: options)
    }

    /// Message content for the quote in a reply or a forward: a sanitized HTML fragment without a document
    /// wrapper. The message's images are embedded as data:, remote ones stay links. Show with loading blocked.
    public static func quotableHTML(_ message: ParsedMessage) -> String {
        DocumentBuilder.fragment(message)
    }
}
