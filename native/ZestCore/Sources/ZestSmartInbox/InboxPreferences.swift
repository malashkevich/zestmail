import Foundation
import ZestCore

/// The user's manual decisions about a message.
public struct InboxMark: Sendable, Hashable, Codable {
    public var messageID: RemoteMessageID
    /// nil means the rules decide. `false` removes even a VIP's message from the important ones.
    public var isImportant: Bool?
    /// "Interesting" does not depend on importance.
    public var isInteresting: Bool
    /// nil means the rules decide.
    public var category: InboxCategory?

    public init(messageID: RemoteMessageID, isImportant: Bool? = nil, isInteresting: Bool = false, category: InboxCategory? = nil) {
        self.messageID = messageID; self.isImportant = isImportant; self.isInteresting = isInteresting; self.category = category
    }
}

/// One change of a mark. The other properties stay as they were.
public enum InboxMarkChange: Sendable, Hashable {
    /// nil means give the decision back to the rules.
    case important(Bool?)
    case interesting(Bool)
    /// nil means give the decision back to the rules.
    case category(InboxCategory?)
}

/// Smart Inbox settings of one account. There is no message content here, only identifiers and addresses.
public struct InboxPreferences: Sendable, Hashable, Codable {
    public enum Mode: String, Sendable, Codable { case smart, newest }

    /// How many marks and correspondents to remember; the oldest are evicted.
    static let markLimit = 2000
    static let recipientLimit = 500

    public var mode: Mode
    /// Addresses in lowercase, in the order they were added.
    public private(set) var vip: [String]
    /// Who was written to from the app, oldest to newest: needed until the Sent folder is loaded.
    public private(set) var sentTo: [String]
    /// Oldest to newest.
    public private(set) var marks: [InboxMark]
    /// What all mail of a sender is, by address in lowercase.
    public private(set) var senderCategories: [String: InboxCategory]

    public init(mode: Mode = .smart, vip: [String] = [], sentTo: [String] = [], marks: [InboxMark] = [],
                senderCategories: [String: InboxCategory] = [:]) {
        self.mode = mode
        self.vip = vip.map(addressKey)
        self.sentTo = sentTo.map(addressKey)
        self.marks = marks
        self.senderCategories = Dictionary(senderCategories.map { (addressKey($0.key), $0.value) }, uniquingKeysWith: { $1 })
    }

    public func mark(for id: RemoteMessageID) -> InboxMark? { marks.last { $0.messageID == id } }

    /// Changes a mark and makes it the most recent. A mark with nothing left in it is removed.
    public mutating func mark(_ id: RemoteMessageID, _ changes: InboxMarkChange...) {
        var mark = mark(for: id) ?? InboxMark(messageID: id)
        for change in changes {
            switch change {
            case .important(let value): mark.isImportant = value
            case .interesting(let value): mark.isInteresting = value
            case .category(let value): mark.category = value
            }
        }
        marks.removeAll { $0.messageID == id }
        if mark.isImportant != nil || mark.isInteresting || mark.category != nil { marks.append(mark) }
        marks = Array(marks.suffix(Self.markLimit))
    }

    /// Message identifiers don't survive a change of the account's backend; VIPs and correspondents stay.
    public mutating func forgetMarks() { marks = [] }

    public func isVIP(_ email: String) -> Bool { vip.contains(addressKey(email)) }

    public mutating func toggleVIP(_ email: String) {
        let key = addressKey(email)
        guard !key.isEmpty else { return }
        if vip.contains(key) { vip.removeAll { $0 == key } } else { vip.append(key) }
    }

    public mutating func rememberRecipients(_ recipients: [EmailAddress]) {
        for recipient in recipients {
            let key = addressKey(recipient.email)
            sentTo.removeAll { $0 == key }
            sentTo.append(key)
        }
        sentTo = Array(sentTo.suffix(Self.recipientLimit))
    }
}

func addressKey(_ email: String) -> String {
    email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
}
