import Foundation
import ZestCore
import ZestStore

/// What the calendar of one account is doing. Lives in memory.
public struct CalendarStatus: Sendable, Equatable {
    public enum Problem: Sendable, Equatable {
        /// No network. The engine retries by itself.
        case offline
        /// The account is signed in without calendar access. Signing in again grants it.
        case accessNeeded
        /// The provider has the calendar switched off for this app or this user; the text is the provider's.
        case unavailable(String)
        /// A new sign-in is needed.
        case signInNeeded
        /// Anything else, a text for display. The engine retries by itself.
        case failed(String)

        /// Retrying by itself is pointless: something has to change first.
        var isBlocking: Bool {
            switch self {
            case .accessNeeded, .unavailable, .signInNeeded: true
            case .offline, .failed: false
            }
        }

        /// What an error of the calendar service means to the user. nil: the work was cancelled, which is not a problem.
        public init?(_ error: any Error) {
            switch error {
            case is CancellationError: return nil
            case CalendarError.accessNotGranted: self = .accessNeeded
            case let CalendarError.serviceUnavailable(message): self = .unavailable(message)
            case BackendError.offline, CalendarError.unreachable: self = .offline
            case BackendError.authenticationRequired: self = .signInNeeded
            case BackendError.rateLimited: self = .failed("The calendar service asked to slow down.")
            default: self = .failed("The calendar service isn’t responding properly. Trying again soon.")
            }
        }
    }

    public var isSyncing = false
    /// The outcome of the last synchronization; nil after a success.
    public var problem: Problem?
    public var lastSyncedAt: Date?
    /// The latest edit the server refused; the edit has been taken back. Stays until `clearWriteFailure()`.
    public var lastWriteFailure: CalendarWriteFailure?
    public init() {}
}

/// An edit that could not be saved.
public struct CalendarWriteFailure: Sendable, Equatable, Identifiable {
    /// Tells two failures with the same text apart.
    public let id: UUID
    public let kind: CalendarEditKind
    /// Empty if the event has no title. For display only, never for a log.
    public let eventTitle: String
    /// The reason, a text for display.
    public let message: String
    /// `CalendarUndo.id` of every edit refused since the last `clearWriteFailure()`, this one included. One refusal can
    /// take several edits along: those sent in the same request, and later ones of an event that was not created. An edit
    /// that moved an event between accounts can fail in either account's engine.
    public let edits: Set<UUID>
}

/// Keeps the calendars of one account in the database up to date and sends the user's edits. The interface learns
/// about events from `Store`, and about trouble from `statuses()`.
///
/// An edit (`create`, `update`, `delete`, `move`, `respond`, `undo`) is in the database when the method returns; sending goes on in the
/// background and survives a restart. Without a network it waits for the next synchronization. If the server refuses
/// it, the edit is taken back and the reason appears in `CalendarStatus.lastWriteFailure`.
///
/// Life cycle: `init` → `start()` → … → `stop()`.
public actor CalendarEngine {
    public nonisolated let store: Store
    public nonisolated let account: AccountID
    private let backend: any CalendarBackend
    private let pollInterval: Duration
    /// How far back a first load goes. Series that began earlier are loaded whole.
    private let history: TimeInterval
    private let now: @Sendable () -> Date
    private nonisolated let broadcaster = Broadcaster(CalendarStatus())

    private var loop: Task<Void, Never>?
    /// The pass in progress. Sending and reading never overlap: a response assembled before a write must not be
    /// applied after it.
    private var running: Task<Void, Never>?
    private var isReading = false
    private var sender: Task<Void, Never>?
    /// Changes on every stop: whoever waited for a pass does not start another one after it.
    private var epoch = 0
    private var watcher: Task<Void, Never>?

    /// After how many server failures in a row an edit is given up.
    private static let maxAttempts = 5

    /// - Parameter pollInterval: the calendar has no push for a desktop app, so it is asked for changes this often.
    public init(store: Store, account: AccountID, backend: any CalendarBackend, pollInterval: Duration = .seconds(300),
                history: TimeInterval = 180 * 86_400, now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.account = account
        self.backend = backend
        self.pollInterval = pollInterval
        self.history = history
        self.now = now
    }

    public nonisolated var status: CalendarStatus { broadcaster.current }
    /// The current status and every change of it.
    public nonisolated func statuses() -> AsyncStream<CalendarStatus> { broadcaster.subscribe() }

    /// Synchronizes now and then keeps doing it. Returns at once.
    public func start() {
        guard loop == nil else { return }
        let pause = pollInterval
        // A move between accounts is two queues: the deletion here waits until the other engine has created the event.
        watcher = Task { [weak self, ready = store.readyCalendarWrites(of: account)] in
            do {
                for try await writes in ready.values where !writes.isEmpty { await self?.sendSoon() }
            } catch {}
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                // After a refusal that a retry cannot cure, wait for `refresh()`.
                if self?.status.problem?.isBlocking != true { await self?.refresh() }
                do { try await Task.sleep(for: pause) } catch { return }
            }
        }
    }

    /// Stops and waits for the work in progress to finish. Unsent edits stay in the database.
    public func stop() async {
        epoch += 1
        loop?.cancel(); loop = nil
        watcher?.cancel(); watcher = nil
        sender?.cancel(); sender = nil
        running?.cancel()
        await running?.value
        broadcaster.update { $0.isSyncing = false }
    }

    /// Synchronizes now: sends the unsent edits, then reads the list of calendars and the events of each.
    /// Simultaneous calls share one pass. Errors are in `status`.
    public func refresh() async { await pass(reading: true) }

    // MARK: - Editing

    /// Creates an event.
    /// - Throws: `CalendarEditError`; then nothing has changed. The same goes for the other edits.
    @discardableResult
    public func create(_ draft: EventDraft, in calendar: CalendarID, notify: GuestNotification = .none) async throws -> CalendarUndo {
        let undo = try await store.createEvent(draft, in: calendar, notify: notify, account: account)
        sendSoon()
        return undo
    }

    /// Changes an event. To move or resize it, pass a patch with only `time`.
    /// - Parameters:
    ///   - occurrence: what the user is looking at, as `Store.occurrences(in:zone:)` gave it.
    ///   - scope: for a series. With `.all` and `.following`, `patch.time` is still the new time of this very
    ///     occurrence: the others move by as many days and to the same time of day.
    @discardableResult
    public func update(_ occurrence: EventOccurrence, _ patch: EventPatch, scope: RecurrenceScope = .this,
                       notify: GuestNotification = .none) async throws -> CalendarUndo {
        let undo = try await store.updateEvent(occurrence, patch, scope: scope, notify: notify, account: account)
        sendSoon()
        return undo
    }

    @discardableResult
    public func delete(_ occurrence: EventOccurrence, scope: RecurrenceScope = .this,
                       notify: GuestNotification = .none) async throws -> CalendarUndo {
        let undo = try await store.deleteEvent(occurrence, scope: scope, notify: notify, account: account)
        sendSoon()
        return undo
    }

    /// Moves an event to another calendar. A series moves as a whole, whichever occurrence is given.
    ///
    /// Between accounts the event is created in the other account and then deleted here, so it gets a new identity: a new
    /// Meet link, and invitations from the new account. The engine of the other account has to be running too.
    /// - Throws: `CalendarEditError.readOnlyCalendar` if either calendar is, `.notOrganizer` for someone else's event.
    @discardableResult
    public func move(_ occurrence: EventOccurrence, to calendar: CalendarID, notify: GuestNotification = .none) async throws -> CalendarUndo {
        let undo = try await store.moveEvent(occurrence, to: calendar, notify: notify, account: account)
        sendSoon()
        return undo
    }

    /// Answers an invitation. The organizer sees the answer; nothing else about the event changes.
    /// - Parameters:
    ///   - occurrence: from the grid or from `MessageInvitation.occurrence`.
    ///   - comment: a note to the organizer. nil keeps the earlier one, an empty string clears it.
    ///   - wholeSeries: answers every occurrence, except for those already answered differently one by one. Means nothing
    ///     for a single event and for an invitation to one occurrence.
    ///   - notify: whether the organizer gets a mail as well. One whose calendar is with another provider learns about the
    ///     answer only from that mail.
    /// - Throws: `CalendarEditError.notInvited` if the calendar's owner is not a guest.
    @discardableResult
    public func respond(to occurrence: EventOccurrence, _ response: AttendeeResponse, comment: String? = nil, wholeSeries: Bool = false,
                        notify: GuestNotification = .all) async throws -> CalendarUndo {
        let undo = try await store.answerEvent(occurrence, response, comment: comment, wholeSeries: wholeSeries, notify: notify, account: account, now: now())
        sendSoon()
        return undo
    }

    /// Asks the server for the event of the invitation in a message, for when the calendar does not have it yet or has an
    /// older version (`MessageInvitation.Standing.notInCalendar`, `.calendarIsBehind`). `Store.invitation(of:)` then
    /// reports the result. One request per editable calendar until the event is found, none if a synchronization has
    /// brought it meanwhile. Call it once per opened message: a second call right after gets the same answer.
    /// - Returns: false if the event is in none of the calendars: it was deleted, or never got there.
    /// - Throws: an error of the backend, or `StoreError.messageNotFound` for a message of another account.
    @discardableResult
    public func fetchInvitedEvent(of message: MessageID) async throws -> Bool {
        let epoch = epoch
        _ = try await store.bodyTarget(message, account: account)
        // Not at the same time as a pass, see `running`.
        while let running {
            await running.value
            if self.epoch != epoch { throw CancellationError() }
        }
        isReading = false
        let lookup = Task {
            defer { self.running = nil }
            return try await self.lookUp(message)
        }
        running = Task { await withTaskCancellationHandler { _ = await lookup.result } onCancel: { lookup.cancel() } }
        return try await lookup.value
    }

    /// Asks the server when these people are busy within `window`. Works only online, and nothing is stored: ask again when
    /// the guests or the days change, and cancel the task of the previous question. Leave the owner out: their events are
    /// in the database.
    /// - Returns: an entry for every address, as given.
    /// - Throws: an error of the backend; `CalendarStatus.Problem(error)` says what it means to the user.
    public nonisolated func busyTimes(of guests: [String], in window: DateInterval) async throws -> [String: GuestAvailability] {
        guard !guests.isEmpty else { return [:] }
        return try await backend.busyTimes(of: guests, in: window)
    }

    private func lookUp(_ message: MessageID) async throws -> Bool {
        guard let invitation = try await store.invitation(of: message).fetch(), let uid = invitation.event.iCalUID else { return false }
        switch invitation.standing {
        case .current, .outdated, .cancelled: return true
        case .notInCalendar, .calendarIsBehind: break
        }
        var calendars = try await store.editableCalendars(of: account)
        if calendars.isEmpty {
            // The first synchronization has not got that far.
            try await store.saveCalendars(try await backend.listCalendars(), account: account)
            calendars = try await store.editableCalendars(of: account)
        }
        for calendar in calendars {
            try Task.checkCancellation()
            let events = try await backend.events(withUID: uid, in: calendar.remoteID)
            guard events.contains(where: { $0.status != .cancelled }) else { continue }
            try await store.apply(fetched: events, to: calendar.id)
            return true
        }
        return false
    }

    /// Reverts an edit made by this engine. Guests are notified the way they were about the edit itself. Does
    /// nothing if the edit is already undone or the server refused it.
    public func undo(_ edit: CalendarUndo) async throws {
        try await store.undoCalendarEdit(edit)
        sendSoon()
    }

    /// The user has seen the message.
    public func clearWriteFailure() {
        broadcaster.update { $0.lastWriteFailure = nil }
    }

    // MARK: - Passes

    private func sendSoon() {
        guard loop != nil, status.problem?.isBlocking != true else { return }
        // A pass that is already waiting to send will take this edit too.
        guard sender == nil else { return }
        sender = Task { await self.pass(reading: false) }
    }

    private func pass(reading: Bool) async {
        let epoch = epoch
        while let running {
            let isEnough = reading && isReading
            await running.value
            if isEnough || self.epoch != epoch { return }
        }
        if !reading { sender = nil }
        isReading = reading
        let task = Task {
            await self.synchronize(reading: reading)
            // Here and not in the caller: whoever else waits must see that the pass is over.
            self.running = nil
        }
        running = task
        await task.value
    }

    private func synchronize(reading: Bool) async {
        if reading { broadcaster.update { $0.isSyncing = true } }
        do {
            let sent = try await sendWrites()
            guard reading || sent.needsReading else {
                if sent.count > 0 { broadcaster.update { $0.problem = nil } }
                return
            }
            broadcaster.update { $0.isSyncing = true }
            try await store.saveCalendars(try await backend.listCalendars(), account: account)
            for target in try await store.calendarsToSync(of: account) {
                try Task.checkCancellation()
                do {
                    try await synchronize(target)
                } catch BackendError.notFound {
                    // Removed between the list and the request; the next pass drops it.
                    continue
                }
            }
            let finished = now()
            broadcaster.update { $0.isSyncing = false; $0.problem = nil; $0.lastSyncedAt = finished }
        } catch {
            let problem = CalendarStatus.Problem(error)
            broadcaster.update { $0.isSyncing = false; if let problem { $0.problem = problem } }
        }
    }

    // MARK: - Sending

    /// Sends the queue in order. Throws if there is no point in going on with the pass; the queue is intact then.
    private func sendWrites() async throws -> (count: Int, needsReading: Bool) {
        var count = 0
        var needsReading = false
        while let outgoing = try await store.takeCalendarWrite(account: account) {
            do {
                try Task.checkCancellation()
                let event = if let write = outgoing.write { try await backend.apply(write, in: outgoing.calendar) } else { RemoteEvent?.none }
                if try await store.confirmCalendarWrite(outgoing, event: event) { needsReading = true }
                count += 1
                continue
            } catch let error as CalendarError {
                try await store.calendarWriteWasNotSent(outgoing)
                throw error
            } catch {
                switch Failure(error) {
                case .offline, .cancelled:
                    throw error
                case .rateLimited, .authentication:
                    try await store.calendarWriteWasNotSent(outgoing)
                    throw error
                case .transient:
                    guard outgoing.attempts + 1 >= Self.maxAttempts else {
                        try await store.countCalendarWriteFailure(outgoing)
                        // The order matters, so the rest waits as well. Reading may still work.
                        return (count, needsReading)
                    }
                case .permanent:
                    if case .server(status: 400, _) = error as? BackendError, outgoing.ids.count > 1 {
                        try await store.separateCalendarWrites(outgoing)
                        continue
                    }
                    if try await store.copyInsteadOfRestoring(outgoing) { continue }
                }
                let refused = try await store.failCalendarWrite(outgoing)
                needsReading = true
                let failure = CalendarWriteFailure(id: UUID(), kind: outgoing.kind, eventTitle: refused.title ?? "", message: Self.reason(error),
                                                   edits: refused.edits.union(status.lastWriteFailure?.edits ?? []))
                broadcaster.update { $0.lastWriteFailure = failure }
            }
        }
        return (count, needsReading)
    }

    private static func reason(_ error: any Error) -> String {
        switch error {
        case BackendError.notFound: "The event no longer exists on the server."
        case BackendError.server(status: 403, _): "You don’t have permission to change this event."
        case let BackendError.server(status, message) where (400..<500).contains(status) && !message.isEmpty:
            "The calendar service refused the change: \(message)"
        case let BackendError.server(status, _) where (400..<500).contains(status): "The calendar service refused the change."
        default: "The calendar service kept failing to save the change. Try again later."
        }
    }

    // MARK: - Reading

    private func synchronize(_ target: CalendarSyncTarget) async throws {
        let start = now().addingTimeInterval(-history)
        var changes = try await backend.changes(in: target.remoteID, since: target.cursor, from: start)
        var replacing = target.cursor == nil
        if changes.resetRequired {
            changes = try await backend.changes(in: target.remoteID, since: nil, from: start)
            replacing = true
        }
        try await store.apply(changes, to: target.id, replacing: replacing)
    }
}
