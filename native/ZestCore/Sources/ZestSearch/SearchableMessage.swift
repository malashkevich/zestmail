import Foundation
import ZestCore

/// A message as search sees it: only what is searched, grouped and ranked by.
///
/// `id` must distinguish physical copies. For folders it already includes the folder and UIDVALIDITY (the
/// adapter builds it that way), so there is no separate composite key here.
public struct SearchableMessage: Sendable, Hashable, Identifiable {
    public var id: RemoteMessageID
    public var threadID: RemoteThreadID?
    public var rfcMessageID: String?
    public var inReplyTo: String?
    public var references: [String]
    public var mailboxIDs: [RemoteMailboxID]
    /// The folder version (UIDVALIDITY), if the backend has one. See `MailboxVersions`.
    public var mailboxVersion: String?
    public var from: [EmailAddress]
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var subject: String
    public var preview: String
    /// nil means the body is not loaded yet. This is not the same as an empty body.
    public var bodyText: String?
    public var date: Date
    public var isRead: Bool
    public var isFlagged: Bool
    public var hasAttachments: Bool

    public init(id: RemoteMessageID, threadID: RemoteThreadID? = nil, rfcMessageID: String? = nil,
                inReplyTo: String? = nil, references: [String] = [], mailboxIDs: [RemoteMailboxID] = [],
                mailboxVersion: String? = nil, from: [EmailAddress] = [], to: [EmailAddress] = [],
                cc: [EmailAddress] = [], subject: String = "", preview: String = "", bodyText: String? = nil,
                date: Date, isRead: Bool = true, isFlagged: Bool = false, hasAttachments: Bool = false) {
        self.id = id; self.threadID = threadID; self.rfcMessageID = rfcMessageID
        self.inReplyTo = inReplyTo; self.references = references
        self.mailboxIDs = mailboxIDs; self.mailboxVersion = mailboxVersion
        self.from = from; self.to = to; self.cc = cc
        self.subject = subject; self.preview = preview; self.bodyText = bodyText; self.date = date
        self.isRead = isRead; self.isFlagged = isFlagged; self.hasAttachments = hasAttachments
    }

    public init(_ header: RemoteHeader, bodyText: String? = nil) {
        self.init(id: header.id, threadID: header.threadID, rfcMessageID: header.rfcMessageID,
                  inReplyTo: header.inReplyTo, references: header.references, mailboxIDs: header.mailboxes,
                  from: header.from, to: header.to, cc: header.cc, subject: header.subject,
                  preview: header.preview, bodyText: bodyText, date: header.date, isRead: header.isRead,
                  isFlagged: header.isFlagged, hasAttachments: header.hasAttachments)
    }

    /// The direct participants of the conversation, without copies.
    var directParticipants: [EmailAddress] { from + to }
    var participants: [EmailAddress] { from + to + cc }
}

/// The latest version of each folder in a batch of messages. When the server changes UIDVALIDITY, all previous
/// messages of that folder are invalid, even if they are not in the batch.
struct MailboxVersions {
    private var current: [RemoteMailboxID: String] = [:]

    init(_ messages: [SearchableMessage]) {
        for message in messages {
            guard let version = message.mailboxVersion, !version.isEmpty else { continue }
            for mailbox in message.mailboxIDs { current[mailbox] = version }
        }
    }

    var isEmpty: Bool { current.isEmpty }

    func isStale(_ message: SearchableMessage) -> Bool {
        message.mailboxIDs.contains { current[$0].map { $0 != message.mailboxVersion } ?? false }
    }
}
