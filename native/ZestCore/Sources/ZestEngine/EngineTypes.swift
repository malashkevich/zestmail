import Foundation
import ZestCore
import ZestStore

/// Engine settings. The defaults are cautious: real servers strictly limit the request rate.
public struct EngineConfiguration: Sendable {
    /// Messages per list page.
    public var pageSize = 50
    /// Containers that load by themselves on the first synchronization. The rest load on `open`.
    public var eagerRoles: [MailboxRole] = [.inbox]
    /// For how many of the newest Inbox messages the body is loaded in advance. 0 means none, in the other mailboxes too.
    /// A body of ordinary mail takes about 100 KB of disk, so this many are some 20 MB.
    public var prefetchCount = 200
    /// The same for the mailbox the user is looking at when it is not Inbox. About a page of the list.
    public var prefetchOpenCount = 50
    /// How many messages on each side of the open one to load, see `SyncEngine.prefetch(around:in:)`. 0 means none.
    public var prefetchReach = 3
    /// How many bodies to load at a time. nil: as many as the backend advises.
    public var prefetchConcurrency: Int?
    /// Larger messages are not loaded in advance: nearly all of it is attachments.
    public var prefetchMaxSize = 2 << 20
    /// How long an opened message that is already being loaded in advance waits for that request. Then it gets a request
    /// of its own: the first one may be waiting for its turn at the server.
    public var prefetchGrace: Duration = .milliseconds(250)
    /// Bodies loaded in advance are saved together, because every change of the database makes the list read its rows
    /// again: when there are this many, when they take this much memory, or when the first of them is this old.
    public var prefetchBatchCount = 20
    public var prefetchBatchBytes = 8 << 20
    public var prefetchBatchAge: Duration = .seconds(10)
    /// The pause between portions of `fetchListHeaders`, so that looking for mailing lists in old mail does not use up the
    /// requests the server allows.
    public var listHeaderPause: Duration = .seconds(10)
    /// The desired size of a `changes` batch; the backend may return more or less.
    public var changesLimit = 100
    /// How many pages per container to reread when the cursor is stale.
    public var rebuildPageLimit = 6
    /// How many identical actions to send in one request. Gmail takes 1000 ids; an IMAP command has to stay a line of
    /// reasonable length.
    public var actionBatchSize = 500
    /// After how many server errors in a row an action is cancelled. No network does not count.
    public var maxActionAttempts = 5
    /// The pause before an automatic retry; doubles up to `retryMaxDelay`.
    public var retryBaseDelay: Duration = .seconds(2)
    public var retryMaxDelay: Duration = .seconds(300)
    /// If the server asks to wait no longer than this, the request waits and retries itself; otherwise it
    /// fails.
    public var maxInlineWait: Duration = .seconds(30)
    /// Reread the container list for its counters no more often than this.
    public var mailboxRefreshInterval: Duration = .seconds(15)
    /// How long a sent message can be taken back.
    public var undoSendDelay: Duration = .seconds(8)
    /// How long after a dropped connection to look for the message in Sent: the server may still have been
    /// receiving it.
    public var sendVerifyDelay: Duration = .seconds(30)
    /// How many times to try sending a message if each time it turns out it was not sent. After an unknown outcome
    /// that the backend cannot clear up (`BackendCapabilities.confirmsUnsent`) there are no more attempts.
    public var maxSendAttempts = 3
    /// Sends the one-click unsubscribe request (RFC 8058). Replaced where nothing may leave the Mac.
    public var sendOneClick: @Sendable (URL) async throws -> Void = { try await OneClickRequest.send(to: $0) }
    /// The time by which snoozed conversations, reminders and scheduled messages come due. Replaced in tests.
    public var now: @Sendable () -> Date = { Date() }
    /// A scheduled message that is later than this (the Mac was asleep, or the app was not running) is not sent without
    /// asking. nil: always sent. `SyncEngine.setLateSendLimit` changes it.
    public var lateSendLimit: TimeInterval? = 3600
    public init() {}
}

/// The user's intent. Messages and containers use the database's local identifiers.
public enum MailIntent: Sendable, Equatable {
    case setRead([MessageID], Bool)
    case setFlagged([MessageID], Bool)
    case archive([MessageID])
    case trash([MessageID])
    /// `from` matters with labels: the user's label the messages are taken from is removed. Without it a move from the list
    /// of a label only adds another one. Folders do not need it.
    case move([MessageID], to: MailboxID, from: MailboxID? = nil)
    /// Only with `capabilities.customLabels`.
    case addLabel([MessageID], MailboxID)
    case removeLabel([MessageID], MailboxID)
    /// Several of the user's labels at once. Only with `capabilities.customLabels`.
    case changeLabels([MessageID], add: [MailboxID], remove: [MailboxID])
    /// To the Junk folder. An account without one cannot do this.
    case markJunk([MessageID])
    /// To Inbox from anywhere: out of Trash, "not junk".
    case moveToInbox([MessageID])
    /// Only with `capabilities.deletesPermanently`, only from Trash and Junk; messages elsewhere are left alone. Cannot be
    /// undone.
    case deletePermanently([MessageID])
}

/// What `SyncEngine.undo` needs to take an action back. Lives in memory only.
public struct MailUndo: Sendable, Equatable {
    let changes: [MessageChange]
    /// What changed in the policy for arriving mail.
    var policy: [PolicyChange] = []
    /// What the action has put down in the schedule and what it has crossed out there.
    var added: [Int64] = []
    var removed: [ScheduledRecord] = []
    /// The action moved nothing, changed no labels, and nothing in the policy or the schedule.
    public var isEmpty: Bool { changes.isEmpty && policy.isEmpty && added.isEmpty && removed.isEmpty }
    public var messages: [MessageID] { changes.map(\.id) }

    /// Two actions that are one step for the user, in the order they were performed. They must be about different messages.
    public static func + (first: MailUndo, second: MailUndo) -> MailUndo {
        MailUndo(changes: first.changes + second.changes, policy: first.policy + second.policy, added: first.added + second.added,
                 removed: first.removed + second.removed)
    }
}

/// The state of the connection to the server. Lives in memory: starts from `idle` after launch.
public struct EngineStatus: Sendable, Equatable {
    public enum Connection: Sendable, Equatable {
        /// No requests yet.
        case idle
        case online
        /// No network. The engine retries by itself.
        case offline
        /// The server asks to wait. The engine will continue by itself.
        case rateLimited
        /// A new sign-in is needed. There are no retries: call `refresh()` after signing in.
        case authenticationRequired
    }
    public var connection: Connection = .idle
    /// A full synchronization (`refresh`) is running.
    public var isSyncing = false
    /// When a full synchronization last finished successfully.
    public var lastSyncedAt: Date?
    /// The last synchronization error, a text for display. nil after a success.
    public var lastError: String?
    public init() {}
}

public enum EngineError: Error, Sendable, Equatable {
    /// The account has no container with this role (for example, an archive folder), the action is unavailable.
    case noMailbox(MailboxRole)
    case labelsNotSupported
    case permanentDeletionNotSupported
    case mailboxesNotSupported
    /// The text says what is wrong with the name.
    case invalidMailboxName(String)
    /// The container cannot be a target: it does not exist or is computed ("All Mail").
    case invalidTarget
    /// The message is no longer on the server.
    case messageUnavailable
    /// The message was received but could not be parsed. The source is saved, `bodyState == .failed`.
    case unreadableMessage
    /// No recipient is specified.
    case noRecipients
    case invalidAddress(String)
    /// The address chosen in From no longer belongs to the account.
    case identityUnavailable(String)
    /// The attachments together exceed the limit.
    case attachmentsTooLarge(limit: Int)
    /// The message is already being sent and cannot be changed.
    case messageIsBeingSent
    /// There is nothing to snooze: only received mail that is not in Trash or Junk can be.
    case nothingToSnooze
    /// The latest message of the conversation is not the user's.
    case alreadyReplied
    /// The time has passed.
    case timeIsPast
}

extension EngineError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .noMailbox(role): "This account has no \(role.rawValue) mailbox."
        case .labelsNotSupported: "This account doesn’t support labels."
        case .permanentDeletionNotSupported: "This account doesn’t support deleting messages permanently."
        case .mailboxesNotSupported: "This account doesn’t let apps change its mailboxes."
        case let .invalidMailboxName(problem): problem
        case .invalidTarget: "Messages can’t be placed in this mailbox."
        case .messageUnavailable: "This message is no longer on the server."
        case .unreadableMessage: "This message is damaged and can’t be displayed."
        case .noRecipients: "Add at least one recipient."
        case let .invalidAddress(address): "“\(address)” isn’t a valid email address."
        case let .identityUnavailable(address): "You can no longer send from \(address). Choose another address in From."
        case let .attachmentsTooLarge(limit):
            "Attachments can’t be larger than \(limit / 1_048_576) MB in total."
        case .nothingToSnooze: "Only received messages can be snoozed."
        case .alreadyReplied: "The latest message in this conversation isn’t yours, so there is no reply to wait for."
        case .timeIsPast: "Choose a time in the future."
        case .messageIsBeingSent: "This message is already being sent."
        }
    }
}

/// How to treat a backend error.
enum Failure {
    /// No network, the outcome is unknown. Retry as many times as needed.
    case offline
    case rateLimited(Duration?)
    case authentication
    case cancelled
    /// A server failure, the outcome is unknown. Retry a limited number of times.
    case transient
    case permanent(ActionFailure)

    init(_ error: any Error) {
        guard let error = error as? BackendError else {
            self = error is CancellationError ? .cancelled : .transient
            return
        }
        switch error {
        case .offline: self = .offline
        case let .rateLimited(retryAfter): self = .rateLimited(retryAfter.map { .seconds(max($0, 0)) })
        case .authenticationRequired: self = .authentication
        case .notFound:
            self = .permanent(.init(code: .notFound, message: "The message or mailbox no longer exists on the server."))
        case .notImplemented:
            self = .permanent(.init(code: .unsupported, message: "This mail service doesn’t support this action."))
        case let .server(status, message):
            // 0 means there was no response; 408 and 429 mean "try later".
            if status >= 400, status < 500, status != 408, status != 429 {
                let detail = message.isEmpty ? "." : ": \(message)"
                self = .permanent(.init(code: .rejected, message: "The server refused this action\(detail)"))
            } else {
                self = .transient
            }
        }
    }

    static func describe(_ error: any Error) -> String {
        switch Failure(error) {
        case .offline: "No connection to the mail server."
        case .rateLimited: "The mail server asked to slow down."
        case .authentication: "Sign in again to continue."
        case .cancelled: "Cancelled."
        case .transient: "The mail server isn’t responding properly. Trying again soon."
        case let .permanent(failure): failure.message
        }
    }
}
