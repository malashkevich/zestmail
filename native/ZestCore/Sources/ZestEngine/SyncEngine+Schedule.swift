import Foundation
import Synchronization
import ZestCore
import ZestStore

// Snoozed conversations, reminders about messages without a reply, messages to be sent later.
//
// Mail servers know nothing of this, so it happens only while the app is running. What has come due meanwhile is caught up
// with at launch and after sleep. Items are stored in the database (StoreSchedule); a timer wakes the engine for the nearest
// one. The timer is only a hint: every check compares absolute times with `configuration.now`, so a change of the clock or of
// the time zone needs nothing but another check.
//
// A snoozed conversation waits in a label or a folder of the app (`AppMailbox`). A reminder moves nothing: the conversation is
// shown at the top of the inbox only here. A scheduled message is an ordinary draft, also on the server, until its time comes.
extension SyncEngine {
    // MARK: - Snooze

    /// Takes the conversations of these messages out of the inbox until `date`, or until somebody replies. The first time the
    /// app's label or folder has to be created, which needs the network. After that works offline.
    @discardableResult
    public func snooze(_ messages: [MessageID], until date: Date) async throws -> MailUndo {
        let now = configuration.now()
        guard date > now else { throw EngineError.timeIsPast }
        let groups = try await store.snoozable(messages, account: account)
        guard !groups.isEmpty else { throw EngineError.nothingToSnooze }
        let mailbox = try await snoozedMailbox()
        var undo = try await perform(.move(groups.flatMap { $0 }, to: mailbox))
        let planned = try await store.addSnoozes(groups.map { $0[0] }, due: date, now: now, account: account)
        undo.added = planned.added; undo.removed += planned.removed
        await armScheduleTimer(checked: now)
        return undo
    }

    /// Back to the inbox right away.
    @discardableResult
    public func unsnooze(_ messages: [MessageID]) async throws -> MailUndo {
        guard let mailbox = try await AppMailbox.snoozed(in: store.mailboxes(of: account).fetch()),
              let inbox = try await store.mailbox(of: account, role: .inbox).fetch() else { throw EngineError.noMailbox(.inbox) }
        let removed = try await store.removeSchedule(of: messages, kinds: [.snooze], account: account)
        var undo = try await perform(.move(messages, to: inbox.id, from: capabilities.customLabels ? mailbox.id : nil))
        undo.removed = removed
        return undo
    }

    private func snoozedMailbox() async throws -> MailboxID {
        func existing() async throws -> MailboxID? { try await AppMailbox.snoozed(in: store.mailboxes(of: account).fetch())?.id }
        if let id = try await existing() { return id }
        // Another copy of the app may have created it, or an earlier attempt.
        try await refreshMailboxes()
        if let id = try await existing() { return id }
        let outer = try await store.mailboxes(of: account).fetch().first { $0.name == AppMailbox.parentName && $0.parentID == nil && $0.role == nil }?.id
        do {
            let parent = if let outer { outer } else { try await createMailbox(named: AppMailbox.parentName) }
            return try await createMailbox(named: AppMailbox.snoozedName, in: parent)
        } catch BackendError.server {
            return try await createMailbox(named: AppMailbox.flatName)
        }
    }

    // MARK: - Reminders

    /// Brings the conversations back at `date` if nobody has replied by then. Conversations whose latest message is not the
    /// user's are skipped; if there are no others, throws `EngineError.alreadyReplied`.
    public func remind(_ messages: [MessageID], at date: Date) async throws {
        let now = configuration.now()
        guard date > now else { throw EngineError.timeIsPast }
        var added = 0
        for message in messages where try await store.addReminder(message, due: date, now: now, account: account) != nil { added += 1 }
        guard added > 0 else { throw EngineError.alreadyReplied }
        await armScheduleTimer(checked: now)
    }

    public func cancelReminder(_ id: ScheduledItem.ID) async throws {
        try await store.removeScheduledItem(id, account: account)
    }

    /// The conversation no longer stands at the top of the inbox. One that is there only because of a reminder disappears
    /// from it; nothing changes on the server.
    @discardableResult
    public func dismissReturned(_ messages: [MessageID]) async throws -> MailUndo {
        MailUndo(changes: [], removed: try await store.removeSchedule(of: messages, kinds: [.snooze, .reminder], account: account, onlyReturned: true))
    }

    /// The user has opened the conversations.
    public func markReturnedSeen(_ messages: [MessageID]) async throws {
        try await store.markReturnedSeen(messages, account: account)
    }

    // MARK: - Send later

    /// The message goes out at `date`. Until then it is a draft, on the server too. `openDraft` takes it back for editing, a
    /// second call changes the time, `send` sends it at once.
    /// - Parameter archiving: as in `send`; the conversation is archived now.
    public func schedule(_ id: DraftID, at date: Date, archiving: Bool = false) async throws {
        let now = configuration.now()
        guard date > now else { throw EngineError.timeIsPast }
        if let owner = try await store.owner(of: id), owner != account { throw StoreError.draftNotFound }
        guard let draft = try await store.draft(id).fetch() else { throw StoreError.draftNotFound }
        guard case .editing = draft.state else { throw EngineError.messageIsBeingSent }
        try checkBeforeSending(draft)
        if archiving {
            _ = try await archivingConversation(of: id) {
                try await self.store.scheduleDraft(id, due: date, now: now)
                return date
            }
        } else {
            try await store.scheduleDraft(id, due: date, now: now)
        }
        kickDrafts()
        await armScheduleTimer(checked: now)
    }

    /// See `EngineConfiguration.lateSendLimit`.
    public func setLateSendLimit(_ limit: TimeInterval?) { lateSendLimit = limit }

    // MARK: - The clock

    /// The clock or the time zone has changed.
    public func clockChanged() { kickSchedule() }

    /// Conversations that have just come back, for notifications. Not those that came back because of a reply: that is news by
    /// itself. Each call is an independent stream; subscribe before `start()`.
    public nonisolated func returnedMail() -> AsyncStream<[ReturnedMail]> { returnedBroadcaster.subscribe() }

    func kickSchedule() {
        background { engine in try await engine.checkSchedule() }
    }

    /// Does everything that is due by now.
    package func checkSchedule() async throws {
        try await coalesced(.schedule) { try await self.checkScheduleOnce() }
    }

    private func checkScheduleOnce() async throws {
        let now = configuration.now()
        let work = try await store.dueWork(now: now, syncedAsOf: syncedAsOf, lateAfter: lateSendLimit, account: account)
        var returned: [ReturnedMail] = []
        for item in work.returns {
            if !item.messages.isEmpty, let inbox = try await store.mailbox(of: account, role: .inbox).fetch() {
                let snoozed = try await AppMailbox.snoozed(in: store.mailboxes(of: account).fetch())?.id
                _ = try await perform(.move(item.messages, to: inbox.id, from: capabilities.customLabels ? snoozed : nil))
            }
            try await store.markReturned(item.item, reason: item.reason, at: now)
            if item.reason != .reply { returned.append(ReturnedMail(message: item.anchor, reason: item.reason)) }
        }
        returnedBroadcaster.announce(returned)
        for draft in work.sends {
            do {
                try await sendScheduled(draft)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // For example, the address to send from has been removed: the user has to decide.
                try await store.holdDraft(draft, problem: (error as? LocalizedError)?.errorDescription ?? Failure.describe(error))
            }
        }
        await armScheduleTimer(checked: now)
        // The answer to "has anybody replied?" has to be fresh. The check runs again after the synchronization.
        if work.needsSync, status.connection != .authenticationRequired { background { try await $0.refresh() } }
    }

    /// Wake up for the nearest item.
    /// - Parameter checked: everything due by this moment has been seen to. What has come due since is not forgotten.
    func armScheduleTimer(checked: Date) async {
        guard isRunning else { return }
        let next = try? await store.nextDueDate(after: checked, account: account)
        scheduleTimer?.cancel(); scheduleTimer = nil
        guard let next, isRunning else { return }
        // Never for long: if the clock was changed and nobody told, that comes to light soon.
        let wait = min(max(next.timeIntervalSince(configuration.now()), 0), Self.longestScheduleWait)
        scheduleTimer = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(wait) + .milliseconds(5))) != nil else { return }
            await self?.kickSchedule()
        }
    }

    private static let longestScheduleWait: TimeInterval = 15 * 60
}

/// A conversation that is back at the top of the inbox.
public struct ReturnedMail: Hashable, Sendable {
    public var message: MessageID
    public var reason: ScheduledItem.Reason
    public init(message: MessageID, reason: ScheduledItem.Reason) { self.message = message; self.reason = reason }
}

extension MailIntent {
    /// The messages leave the inbox.
    func putsAway(inbox: MailboxID?) -> Bool {
        switch self {
        case .archive, .trash, .markJunk, .deletePermanently: true
        case let .move(_, to: target, from: _): target != inbox
        default: false
        }
    }
}

final class ReturnedBroadcaster: Sendable {
    private let listeners = Mutex<[UUID: AsyncStream<[ReturnedMail]>.Continuation]>([:])

    deinit {
        for listener in listeners.withLock({ Array($0.values) }) { listener.finish() }
    }

    func announce(_ mail: [ReturnedMail]) {
        guard !mail.isEmpty else { return }
        for listener in listeners.withLock({ Array($0.values) }) { listener.yield(mail) }
    }

    func subscribe() -> AsyncStream<[ReturnedMail]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [ReturnedMail].self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.listeners.withLock { _ = $0.removeValue(forKey: id) }
        }
        listeners.withLock { $0[id] = continuation }
        return stream
    }
}
