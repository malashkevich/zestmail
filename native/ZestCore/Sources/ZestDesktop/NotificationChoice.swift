import ZestCore
import ZestStore

/// Which new messages to tell about: the general settings and, stronger than those, what is set for a sender.
///
/// Mail from blocked senders, in muted conversations and in the Screener never gets this far: `Store.newMail` leaves it out.
public struct NotificationChoice: Sendable {
    public enum Verdict: Sendable, Equatable {
        case yes, no
        /// Only if Smart Inbox finds the conversation important.
        case ifImportant
    }

    /// The main switch. Off means nothing at all.
    public var isOn: Bool
    public var onlyImportant: Bool
    public var senders: SenderDecisions<SenderNotification>

    public init(isOn: Bool, onlyImportant: Bool, senders: SenderDecisions<SenderNotification> = .init()) {
        self.isOn = isOn; self.onlyImportant = onlyImportant; self.senders = senders
    }

    public func verdict(on sender: EmailAddress?) -> Verdict {
        guard isOn else { return .no }
        switch sender.flatMap({ senders($0.email) })?.value {
        case .always: return .yes
        case .never: return .no
        case nil: return onlyImportant ? .ifImportant : .yes
        }
    }
}
