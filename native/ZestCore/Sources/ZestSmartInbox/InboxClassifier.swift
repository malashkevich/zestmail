import Foundation
import ZestCore

/// What the classifier needs to know about a message. The app's list row can implement this itself.
public protocol InboxClassifiable {
    var id: RemoteMessageID { get }
    var from: [EmailAddress] { get }
    var to: [EmailAddress] { get }
    var isRead: Bool { get }
    var isFlagged: Bool { get }
    /// Sent to a mailing list or in bulk: the same mail that the search calls newsletters, see `ListHeaders.isBulk`.
    var isBulk: Bool { get }
    /// Carries a calendar event.
    var hasInvitation: Bool { get }
}

extension RemoteHeader: InboxClassifiable {
    public var isBulk: Bool { list?.isBulk ?? false }
    /// Not known without the body.
    public var hasInvitation: Bool { false }
}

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

    /// The user has said so about this message or its sender. The rest only follows from the correspondence: such mail
    /// is from people, but does not stand above the others.
    public var isExplicit: Bool {
        switch self {
        case .markedImportant, .vipSender, .flagged: true
        case .writtenTo, .savedContact: false
        }
    }
}

public struct InboxClassification: Sendable, Hashable {
    /// Where the category comes from, the strongest first.
    public enum Basis: Sendable, Hashable { case conversation, sender, ranker, rules }

    /// nil means there is nothing special about the message.
    public var reason: InboxReason?
    public var isVIP: Bool
    /// The importance was set by hand.
    public var isManual: Bool
    public var isInteresting: Bool
    public var category: InboxCategory
    public var basis: Basis

    public init(reason: InboxReason? = nil, isVIP: Bool = false, isManual: Bool = false, isInteresting: Bool = false,
                category: InboxCategory = .people, basis: Basis = .rules) {
        self.reason = reason; self.isVIP = isVIP; self.isManual = isManual; self.isInteresting = isInteresting
        self.category = category; self.basis = basis
    }
}

/// A second opinion about a conversation, for a later ranker that reads more than the rules do. It gets the messages newest
/// first; nil means it has nothing to say. It is asked for every row of the list, so it must answer at once from what it has
/// already worked out. What the user has decided is above it, the rules are below.
public typealias InboxRanker = @Sendable (_ conversation: [RemoteMessageID]) -> InboxCategory?

/// Smart Inbox rules. Contacts and correspondence raise only personal messages that came directly to the user.
/// Manual decisions also apply to automated messages and messages to a group.
public struct InboxClassifier: Sendable {
    /// The mailbox address and every other address the user writes from.
    private let own: Set<String>
    private let correspondents: [String: InboxCorrespondent]
    private let vip: Set<String>
    private let sentTo: Set<String>
    private let marks: [RemoteMessageID: InboxMark]
    private let senderCategories: [String: InboxCategory]
    private let ranker: InboxRanker?

    public init(owner: String, aliases: Set<String> = [], correspondents: [InboxCorrespondent], preferences: InboxPreferences,
                ranker: InboxRanker? = nil) {
        own = Set(aliases.map(addressKey)).union([addressKey(owner)])
        self.correspondents = Dictionary(correspondents.map { (addressKey($0.email), $0) }, uniquingKeysWith: { $1 })
        vip = Set(preferences.vip)
        sentTo = Set(preferences.sentTo)
        marks = Dictionary(preferences.marks.map { ($0.messageID, $0) }, uniquingKeysWith: { $1 })
        senderCategories = preferences.senderCategories
        self.ranker = ranker
    }

    public func classify(_ message: some InboxClassifiable) -> InboxClassification { classify(conversation: [message]) }

    /// - Parameter conversation: its messages newest first, at least one.
    public func classify(conversation: [some InboxClassifiable]) -> InboxClassification {
        let senders = conversation.map { addressKey($0.from.first?.email ?? "") }
        var result = importance(conversation, senders)
        (result.category, result.basis) = category(conversation, senders)
        return result
    }

    // MARK: - Importance

    /// The latest decision made by hand counts for the whole conversation. Without one, an unread message that is important
    /// makes it important.
    private func importance(_ conversation: [some InboxClassifiable], _ senders: [String]) -> InboxClassification {
        func result(_ index: Int) -> InboxClassification {
            let message = conversation[index], mark = marks[message.id]
            return InboxClassification(reason: reason(message, sender: senders[index], mark: mark), isVIP: vip.contains(senders[index]),
                                       isManual: mark?.isImportant != nil, isInteresting: mark?.isInteresting ?? false)
        }
        let newest = result(0)
        guard conversation.count > 1, !newest.isManual else { return newest }
        let older = conversation.indices.dropFirst().map(result)
        if let manual = older.first(where: \.isManual) { return manual }
        let candidates = [newest] + zip(conversation.dropFirst(), older).filter { !$0.0.isRead }.map(\.1)
        return candidates.first { $0.reason?.isExplicit == true } ?? candidates.first { $0.reason != nil } ?? newest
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

    // MARK: - Category

    private func category(_ conversation: [some InboxClassifiable], _ senders: [String]) -> (InboxCategory, InboxClassification.Basis) {
        if let chosen = conversation.lazy.compactMap({ marks[$0.id]?.category }).first { return (chosen, .conversation) }
        // The newest message that is not the user's own says what the conversation is.
        guard let index = senders.firstIndex(where: { !own.contains($0) }) else { return (.people, .rules) }
        if let chosen = senderCategories[senders[index]] { return (chosen, .sender) }
        if let ranked = ranker?(conversation.map(\.id)) { return (ranked, .ranker) }
        // Somebody the user knows is never lost among the machines, even when they write through a mailing list.
        if senders.contains(where: isKnown) { return (.people, .rules) }
        let message = conversation[index]
        if message.isBulk { return (.newsletters, .rules) }
        return (message.hasInvitation || MachineSender.matches(senders[index]) ? .notifications : .people, .rules)
    }

    private func isKnown(_ sender: String) -> Bool {
        if sentTo.contains(sender) { return true }
        return correspondents[sender].map { $0.hasWrittenTo || $0.isSaved } ?? false
    }
}
