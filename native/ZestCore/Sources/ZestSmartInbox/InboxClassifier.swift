import Foundation
import ZestCore

/// What the classifier needs to know about a message. The app's list row can implement this itself.
public protocol InboxClassifiable {
    var id: RemoteMessageID { get }
    var from: [EmailAddress] { get }
    var to: [EmailAddress] { get }
    var isFlagged: Bool { get }
}

extension RemoteHeader: InboxClassifiable {}

/// A person known from contacts or correspondence. Built from ZestSearch's `MailPerson` or by a database query:
/// the modules don't depend on each other.
public struct InboxCorrespondent: Sendable, Hashable {
    public var email: String
    public var isSaved: Bool
    /// The user wrote to them personally.
    public var hasWrittenTo: Bool

    public init(email: String, isSaved: Bool = false, hasWrittenTo: Bool = false) {
        self.email = email; self.isSaved = isSaved; self.hasWrittenTo = hasWrittenTo
    }
}

/// Why the message is among the important ones. Shown to the user.
public enum InboxReason: String, Sendable, Hashable, Codable, CaseIterable {
    case markedImportant, vipSender, flagged, writtenTo, savedContact

    public var label: String {
        switch self {
        case .markedImportant: "Marked important"
        case .vipSender: "VIP sender"
        case .flagged: "Flagged"
        case .writtenTo: "You’ve written to them"
        case .savedContact: "In your contacts"
        }
    }
}

public struct InboxClassification: Sendable, Hashable {
    /// nil means the message is in the "Other" section.
    public var reason: InboxReason?
    public var isVIP: Bool
    /// The importance was set by hand.
    public var isManual: Bool
    public var isInteresting: Bool

    public init(reason: InboxReason? = nil, isVIP: Bool = false, isManual: Bool = false, isInteresting: Bool = false) {
        self.reason = reason; self.isVIP = isVIP; self.isManual = isManual; self.isInteresting = isInteresting
    }

    public var group: InboxGroup { reason == nil ? .other : .important }
}

/// Smart Inbox rules. Contacts and correspondence raise only personal messages that came directly to the user.
/// Manual decisions also apply to automated messages and messages to a group.
public struct InboxClassifier: Sendable {
    /// The mailbox address and every other address the user writes from.
    private let own: Set<String>
    private let correspondents: [String: InboxCorrespondent]
    private let vip: Set<String>
    private let sentTo: Set<String>
    private let marks: [RemoteMessageID: InboxMark]

    public init(owner: String, aliases: Set<String> = [], correspondents: [InboxCorrespondent], preferences: InboxPreferences) {
        own = Set(aliases.map(addressKey)).union([addressKey(owner)])
        self.correspondents = Dictionary(correspondents.map { (addressKey($0.email), $0) }, uniquingKeysWith: { $1 })
        vip = Set(preferences.vip)
        sentTo = Set(preferences.sentTo)
        marks = Dictionary(preferences.marks.map { ($0.messageID, $0) }, uniquingKeysWith: { $1 })
    }

    public func classify(_ message: some InboxClassifiable) -> InboxClassification {
        let sender = addressKey(message.from.first?.email ?? "")
        let mark = marks[message.id]
        return InboxClassification(reason: reason(message, sender: sender, mark: mark), isVIP: vip.contains(sender),
                                   isManual: mark?.isImportant != nil, isInteresting: mark?.isInteresting ?? false)
    }

    private func reason(_ message: some InboxClassifiable, sender: String, mark: InboxMark?) -> InboxReason? {
        if let isImportant = mark?.isImportant { return isImportant ? .markedImportant : nil }
        if vip.contains(sender) { return .vipSender }
        if message.isFlagged { return .flagged }
        guard !sender.isEmpty, !own.contains(sender), !isAutomated(sender) else { return nil }
        guard message.to.contains(where: { own.contains(addressKey($0.email)) }) else { return nil }
        let person = correspondents[sender]
        if person?.hasWrittenTo == true || sentTo.contains(sender) { return .writtenTo }
        if person?.isSaved == true, message.to.count == 1 { return .savedContact }
        return nil
    }
}

/// `/^(?:no[._-]?reply|do[._-]?not[._-]?reply|mailer-daemon)(?:[+@._-]|$)/` on a lowercase address.
func isAutomated(_ sender: String) -> Bool {
    [["no", "reply"], ["do", "not", "reply"], ["mailer-daemon"]].contains { parts in
        var rest = sender[...]
        for (index, part) in parts.enumerated() {
            if index > 0, let next = rest.first, "._-".contains(next) { rest.removeFirst() }
            guard rest.hasPrefix(part) else { return false }
            rest.removeFirst(part.count)
        }
        return rest.first.map { "+@._-".contains($0) } ?? true
    }
}
