import Foundation
import ZestCore

// What the interface sees. Only values, all Sendable and Equatable.

public struct Account: Identifiable, Hashable, Sendable {
    public var id: AccountID
    /// Which backend serves the account. Only the app's composition root understands it.
    public var kind: String
    public var email: String
    /// As the server gave it, or as it was at sign-in. What mail goes out under is `SenderSettings.accountName`.
    public var displayName: String?
    public var backendConfig: Data?
}

public struct MailboxItem: Identifiable, Hashable, Sendable {
    public var id: MailboxID
    public var accountID: AccountID
    public var name: String
    public var kind: ContainerKind
    /// nil means a custom container.
    public var role: MailboxRole?
    public var parentID: MailboxID?
    /// Already takes into account actions that have not reached the server yet.
    public var unreadCount: Int
    public var totalCount: Int
}

/// The loading state of a container's list.
public struct MailboxPaging: Hashable, Sendable {
    /// false means the container has not been opened yet (`SyncEngine.open`).
    public var firstPageLoaded: Bool
    /// true means there is nothing older on the server.
    public var reachedEnd: Bool
    public init(firstPageLoaded: Bool = false, reachedEnd: Bool = false) {
        self.firstPageLoaded = firstPageLoaded; self.reachedEnd = reachedEnd
    }
}

/// What a row of a grouped list stands for. Unlike the id of the newest message, it does not change when mail arrives.
public enum ConversationKey: Hashable, Sendable {
    case thread(ThreadID)
    /// Not part of a conversation, or the list is not grouped.
    case message(MessageID)
}

/// The little that an action on many messages has to know about each of them.
public struct MessageMarks: Hashable, Sendable, Identifiable {
    public var id: MessageID
    public var threadID: ThreadID?
    public var isRead: Bool
    public var isFlagged: Bool
    public init(id: MessageID, threadID: ThreadID?, isRead: Bool, isFlagged: Bool) {
        self.id = id; self.threadID = threadID; self.isRead = isRead; self.isFlagged = isFlagged
    }
}

/// The position of a row in the list: newest first, by id for equal dates.
public struct ListCursor: Hashable, Sendable {
    let date: Int64
    let id: Int64
}

/// A message list row.
public struct MessageRow: Identifiable, Hashable, Sendable {
    public var id: MessageID
    public var from: [EmailAddress]
    public var to: [EmailAddress]
    public var subject: String
    public var preview: String
    public var date: Date
    public var isRead: Bool
    public var isFlagged: Bool
    public var isAnswered: Bool
    public var isDraft: Bool
    public var hasAttachments: Bool
    /// The message carries an iCalendar part: an invitation, an answer to one, or just an event. Known once the body is
    /// loaded, false until then. See `Store.invitation(of:)`.
    public var hasInvitation = false
    /// Sent to a mailing list or in bulk: what the search finds with `is:newsletter`.
    public var isBulk = false
    public var threadID: ThreadID?
    /// How many messages of this thread are in the database, in all containers.
    public var threadMessageCount: Int
    /// Pass to `messages(in:limit:after:)` to get rows older than this one.
    public var cursor: ListCursor { ListCursor(date: date.databaseMillis, id: id.rawValue) }
}

public enum BodyState: String, Sendable, Codable {
    case none, loaded
    /// The message was received but could not be parsed; the source is saved.
    case failed
}

public struct StoredAttachment: Identifiable, Hashable, Sendable {
    public var id: Int64
    /// Stable within the message.
    public var partID: String
    /// The name as in the message. For display; the file on disk may be called differently.
    public var filename: String
    public var mimeType: String
    public var size: Int
    /// Without angle brackets.
    public var contentID: String?
    /// An image inside the HTML, not an attachment from the list.
    public var isInline: Bool
    public var fileURL: URL
}

public struct StoredBody: Hashable, Sendable {
    /// As in the message, NOT sanitized. Show only through MessageRenderer.
    public var html: String?
    public var text: String?
    /// The original RFC 822 message.
    public var rawURL: URL
    /// Attachments and inline parts.
    public var attachments: [StoredAttachment]
}

/// The whole message: headers, containers, body.
public struct MessageDetail: Identifiable, Hashable, Sendable {
    public var row: MessageRow
    public var accountID: AccountID
    public var cc: [EmailAddress]
    public var size: Int?
    /// Without angle brackets.
    public var rfcMessageID: String?
    public var inReplyTo: String?
    public var references: [String]
    public var mailboxIDs: Set<MailboxID>
    public var bodyState: BodyState
    /// nil until `bodyState == .loaded`.
    public var body: StoredBody?
    public var id: MessageID { row.id }
}

public struct ThreadItem: Identifiable, Hashable, Sendable {
    public var id: ThreadID
    /// The subject of the earliest message.
    public var subject: String
    public var lastDate: Date
    public var messageCount: Int
}

/// A message among the others of its thread: enough for a collapsed card and to look it up in the CRM.
public struct ConversationMessage: Identifiable, Hashable, Sendable {
    public var row: MessageRow
    public var cc: [EmailAddress]
    /// Without angle brackets.
    public var rfcMessageID: String?
    public var id: MessageID { row.id }
}

public enum ActionState: String, Sendable, Codable {
    /// Waiting to be sent.
    case queued
    case sending
    /// The server has performed it; waiting for the synchronization that confirms it.
    case confirmed
    /// The server refused, the local change is undone.
    case failed
}

public struct ActionFailure: Hashable, Sendable {
    public enum Code: String, Sendable, Codable {
        case rejected, notFound, unsupported, serverError
    }
    public var code: Code
    /// A ready text for display.
    public var message: String
    public init(code: Code, message: String) { self.code = code; self.message = message }
}

public struct ActionItem: Identifiable, Hashable, Sendable {
    public var id: ActionID
    public var messageID: MessageID
    public var messageSubject: String
    public var action: MessageAction
    public var state: ActionState
    public var attempts: Int
    public var createdAt: Date
    /// Only when `state == .failed`.
    public var failure: ActionFailure?
}
