import Foundation
import ZestCore
import ZestStore

// Decisions about arriving mail. `Store` applies them in the transaction that writes new messages, see StorePolicy; here are
// the ones that move messages too. All of them work offline, and the result can be given to `undo`.
extension SyncEngine {
    /// New mail from these senders goes to Trash or Junk, whatever `MailPolicy.blockedPlace` says, and is not announced.
    /// - Parameter cleaning: also move what is in Inbox from them now.
    @discardableResult
    public func block(_ senders: [SenderKey], cleaning: Bool = false) async throws -> MailUndo {
        try await decide(.blocked, about: senders, cleaning: cleaning)
    }

    /// New mail from these senders comes in. What was moved while they were blocked stays where it is. While the Screener is
    /// on, they are allowed: the user has seen them already.
    @discardableResult
    public func unblock(_ senders: [SenderKey]) async throws -> MailUndo {
        let isScreening = try await store.mailPolicy(of: account).fetch().isScreening
        return try await decide(isScreening ? .allowed : nil, about: senders, cleaning: false)
    }

    /// The Screener lets these senders through, now and later.
    @discardableResult
    public func allow(_ senders: [SenderKey]) async throws -> MailUndo {
        try await decide(.allowed, about: senders, cleaning: false)
    }

    /// Nothing is decided about these senders any more.
    @discardableResult
    public func forgetDecision(about senders: [SenderKey]) async throws -> MailUndo {
        try await decide(nil, about: senders, cleaning: false)
    }

    /// Archives the conversations of these messages, now and whenever something new comes in them. A message addressed to the
    /// owner alone ends that.
    @discardableResult
    public func mute(_ messages: [MessageID]) async throws -> MailUndo {
        let (changes, policy) = try await store.mute(messages, account: account)
        kickQueue()
        // One that had come back to the top is dealt with, as after archiving.
        let returned = try await store.removeSchedule(of: messages, kinds: [.snooze, .reminder], account: account, onlyReturned: true)
        return MailUndo(changes: changes, policy: policy, removed: returned)
    }

    /// The messages stay where they are.
    public func unmute(_ messages: [MessageID]) async throws {
        try await store.unmute(messages, account: account)
    }

    private func decide(_ decision: SenderDecision?, about senders: [SenderKey], cleaning: Bool) async throws -> MailUndo {
        let (changes, policy) = try await store.decide(decision, about: senders, cleaning: cleaning, account: account)
        kickQueue()
        let returned = try await store.removeSchedule(of: changes.map(\.id), kinds: [.snooze, .reminder], account: account, onlyReturned: true)
        // What the Screener has let through may be a reply to a snoozed conversation.
        kickSchedule()
        return MailUndo(changes: changes, policy: policy, removed: returned)
    }
}
