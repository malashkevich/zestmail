import Foundation
import ZestCore
import ZestStore

/// What a notification leads to. The identifier outlives the app: the user may click a notification of the
/// previous launch.
public enum NotificationTarget: Hashable, Sendable {
    case message(AccountID, MessageID)
    /// Several new messages at once.
    case inbox(AccountID)
    /// A reminder of an event. `Store.occurrence(_:zone:)` finds it.
    case event(AccountID, EventOccurrence.ID)
    /// A conversation is back at the top of the inbox: from snooze, or because nobody has replied.
    case returned(AccountID, MessageID)
    /// Scheduled messages that were not sent.
    case unsent(AccountID)

    public var account: AccountID {
        switch self {
        case let .message(account, _), let .inbox(account), let .event(account, _), let .returned(account, _), let .unsent(account): account
        }
    }

    public var identifier: String {
        switch self {
        case let .message(account, message): "message-\(account.rawValue)-\(message.rawValue)"
        case let .inbox(account): "inbox-\(account.rawValue)"
        case let .returned(account, message): "returned-\(account.rawValue)-\(message.rawValue)"
        case let .unsent(account): "unsent-\(account.rawValue)"
        case let .event(account, occurrence): "event-\(account.rawValue)-\(occurrence)"
        }
    }

    public init?(identifier: String) {
        if identifier.hasPrefix("event-") {
            // The start inside the id can be negative, with a hyphen of its own.
            let parts = identifier.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let account = Int64(parts[1]) else { return nil }
            let numbers = parts[2].split(separator: ":", omittingEmptySubsequences: false)
            guard numbers.count == 2, numbers.allSatisfy({ Int64($0) != nil }) else { return nil }
            self = .event(AccountID(rawValue: account), String(parts[2]))
            return
        }
        let parts = identifier.split(separator: "-", omittingEmptySubsequences: false)
        let numbers = parts.dropFirst().compactMap { Int64($0) }
        guard numbers.count == parts.count - 1 else { return nil }
        switch (parts.first, numbers.count) {
        case ("message", 2): self = .message(AccountID(rawValue: numbers[0]), MessageID(rawValue: numbers[1]))
        case ("returned", 2): self = .returned(AccountID(rawValue: numbers[0]), MessageID(rawValue: numbers[1]))
        case ("unsent", 1): self = .unsent(AccountID(rawValue: numbers[0]))
        case ("inbox", 1): self = .inbox(AccountID(rawValue: numbers[0]))
        default: return nil
        }
    }
}

/// The buttons of notifications.
public enum NotificationAction: String, CaseIterable, Sendable {
    case archive, markRead, reply
    /// Opens `MailNotification.url`, the video call of an event.
    case join

    /// The buttons of a message, in order.
    public static let forMessages: [NotificationAction] = [.archive, .markRead, .reply]
    /// The buttons of a reminder of an event with a video call.
    public static let forCalls: [NotificationAction] = [.join]

    public var title: String {
        switch self {
        case .archive: "Archive"
        case .markRead: "Mark as Read"
        case .reply: "Reply"
        case .join: "Join"
        }
    }

    /// The action continues in the app's window.
    public var opensApp: Bool { self == .reply }
}

/// One notification: about mail, or a reminder of an event.
public struct MailNotification: Hashable, Sendable {
    public var target: NotificationTarget
    public var title: String
    public var subtitle: String
    public var body: String
    /// Notifications of one conversation are stacked together.
    public var group: String
    /// The video call of the event. The system's notification has to carry it to the click: the app may be another
    /// launch by then.
    public var url: URL?

    /// The buttons, in order. The summary of several messages has none: it is unclear what they would apply to.
    public var actions: [NotificationAction] {
        switch target {
        case .message: NotificationAction.forMessages
        case .inbox, .returned, .unsent: []
        case .event: url == nil ? [] : NotificationAction.forCalls
        }
    }
    public var hasActions: Bool { !actions.isEmpty }

    /// More messages than this at once (the Mac was asleep) come as one notification.
    static let individualLimit = 5

    /// - Parameter rows: new messages, oldest first.
    public static func make(for rows: [MessageRow], account: AccountID) -> [MailNotification] {
        guard rows.count > individualLimit else { return rows.map { MailNotification($0, account: account) } }
        // The latest senders first.
        var senders: [String] = []
        for row in rows.reversed() {
            let name = sender(row)
            if !senders.contains(name) { senders.append(name) }
        }
        let shown = senders.prefix(3), rest = senders.count - shown.count
        let names = shown.joined(separator: ", ") + (rest > 0 ? " and \(rest) more" : "")
        return [MailNotification(target: .inbox(account), title: "\(rows.count) New Messages", subtitle: "", body: names,
                                 group: "inbox-\(account.rawValue)")]
    }

    private init(_ row: MessageRow, account: AccountID) {
        self.init(target: .message(account, row.id), title: Self.sender(row),
                  subtitle: row.subject.isEmpty ? "(No Subject)" : row.subject, body: row.preview,
                  group: row.threadID.map { "thread-\(account.rawValue)-\($0.rawValue)" } ?? "inbox-\(account.rawValue)")
    }

    /// - Parameter isNoReply: nobody has replied to the message; otherwise it is back from snooze.
    static func returned(_ row: MessageRow, isNoReply: Bool, account: AccountID) -> MailNotification {
        let people = isNoReply ? row.to : row.from
        return MailNotification(target: .returned(account, row.id), title: people.first?.displayName ?? "(No Recipient)",
                                subtitle: isNoReply ? "No reply yet" : "Back from snooze", body: row.subject.isEmpty ? "(No Subject)" : row.subject,
                                group: row.threadID.map { "thread-\(account.rawValue)-\($0.rawValue)" } ?? "inbox-\(account.rawValue)")
    }

    static func unsent(_ subjects: [String], account: AccountID) -> MailNotification {
        MailNotification(target: .unsent(account), title: subjects.count == 1 ? "A Scheduled Message Was Not Sent" : "\(subjects.count) Scheduled Messages Were Not Sent",
                         subtitle: "", body: subjects.map { $0.isEmpty ? "(No Subject)" : $0 }.joined(separator: ", "), group: "inbox-\(account.rawValue)")
    }

    init(target: NotificationTarget, title: String, subtitle: String, body: String, group: String, url: URL? = nil) {
        self.url = url
        self.target = target; self.title = title; self.subtitle = subtitle; self.body = body; self.group = group
    }

    private static func sender(_ row: MessageRow) -> String { row.from.first?.displayName ?? "(No Sender)" }
}

/// The number on the app's icon.
public enum DockBadge {
    /// nil means no badge.
    public static func text(unread: Int) -> String? { unread > 0 ? "\(unread)" : nil }
}
