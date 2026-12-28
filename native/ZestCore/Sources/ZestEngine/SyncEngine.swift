import Foundation
import ZestCore
import ZestStore

/// Synchronization of one account: server changes go to the database, user actions go to the server.
///
/// Life cycle: `init` → `start()` → … → `stop()`. One engine per account.
///
/// The interface learns about data only from `Store`; engine methods return when the work is done, but the
/// result arrives through observation. The only thing the engine reports itself is `status`.
///
/// Files: SyncEngine+Sync (synchronization), +Search (server search), +Actions (action queue), +Bodies (message
/// bodies), +Prefetch (bodies in advance), +Drafts (drafts and sending).
public actor SyncEngine {
    public nonisolated let store: Store
    public nonisolated let account: AccountID
    /// The interface uses them to decide which actions to show (for example, labels).
    public nonisolated let capabilities: BackendCapabilities
    let backend: any MailBackend
    let configuration: EngineConfiguration
    nonisolated let broadcaster = StatusBroadcaster()
    nonisolated let newMailBroadcaster = NewMailBroadcaster()

    var isRunning = false

    /// A logical clock: the order of "request started" / "action performed", independent of the system time.
    private var clock: UInt64 = 0

    // Coalescing of identical requests.
    enum FlightKey: Hashable {
        case cycle, mailboxes, queue, drafts, schedule
        case scope(StoredScope)
        case open(MailboxID), more(MailboxID)
    }
    private struct Flight {
        var running: Task<Void, any Error>
        var queued: Task<Void, any Error>?
    }
    private var flights: [FlightKey: Flight] = [:]

    // Retries.
    private var retryTask: Task<Void, Never>?
    private var consecutiveFailures = 0
    private var blockedUntil: ContinuousClock.Instant?
    private var eventsTask: Task<Void, Never>?

    // Synchronization, see SyncEngine+Sync.
    /// Grows when the known server state changes: a response with counters requested earlier is stale.
    var stateEpoch = 0
    var countsTask: Task<Void, Never>?
    var lastMailboxRefresh: ContinuousClock.Instant?
    /// Grows on every rebuild: a page requested before it is no longer valid.
    var rebuilds = 0
    var pageFetches = 0
    /// Messages about which fresher information arrived while pages were loading, and when.
    var touched: [RemoteMessageID: UInt64] = [:]
    /// Messages that synchronization has inserted but not announced yet, and when the scope was read before them.
    /// They wait here for the end of the pass, even if it takes a retry.
    var newcomers: [StoredScope: (since: Date, ids: [MessageID])] = [:]

    // Actions, see SyncEngine+Actions.
    var isSending = false
    /// When the server confirmed an action. Actions of the previous launch have no entry: they are certainly
    /// earlier.
    var confirmedAt: [ActionID: UInt64] = [:]
    var serverFailures: [ActionID: Int] = [:]
    /// Sending failed; leave the queue alone until the automatic retry.
    var queuePause: QueuePause?
    enum QueuePause { case offline, serverTrouble }

    // Drafts and outgoing messages, see SyncEngine+Drafts.
    var draftsTimer: Task<Void, Never>?
    var draftsFailures = 0
    /// The server is failing: leave drafts and outgoing messages alone until this moment.
    var draftsPausedUntil: ContinuousClock.Instant?
    /// Previous ids of the drafts written in this launch.
    var replacedDrafts: Set<RemoteMessageID> = []

    // Snoozed conversations, reminders, scheduled messages, see SyncEngine+Schedule.
    nonisolated let returnedBroadcaster = ReturnedBroadcaster()
    var scheduleTimer: Task<Void, Never>?
    /// All mail that had arrived by this moment is in the database.
    var syncedAsOf: Date?
    var lateSendLimit: TimeInterval?

    // Bodies, see SyncEngine+Bodies.
    var bodyLoads: [MessageID: BodyLoad] = [:]
    /// How many bodies the user is waiting for.
    var userLoads = 0

    // Bodies in advance, see SyncEngine+Prefetch.
    /// The mailbox the user is looking at.
    var viewedMailbox: MailboxID?
    var prefetchPlan: Task<Void, Never>?
    var plansAgain = false
    var prefetchQueue: [MessageID] = []
    /// Next to the open message, the nearest first. They go before `prefetchQueue`.
    var nearbyQueue: [MessageID] = []
    var prefetching: [MessageID: Prefetch] = [:]
    /// How many times loading in advance has failed.
    var prefetchFailures: [MessageID: Int] = [:]
    /// Server failures in a row, whatever the message.
    var prefetchTroubles = 0
    /// Loading in advance has stopped because of the connection; a success of anything else starts it again.
    var prefetchInterrupted = false
    /// Loaded in advance and not in the database yet.
    var unsavedBodies: [MessageID: DownloadedBody] = [:]
    /// When the first of those that are not being saved yet has come.
    var unsavedSince: ContinuousClock.Instant?
    var beingSaved: Set<MessageID> = []
    var saveTask: Task<Void, Never>?
    /// Another portion has become due while one was being saved.
    var savesAgain = false
    var examineTask: Task<Void, Never>?
    var wantsExamination = false

    // Mailing lists, see SyncEngine+Lists.
    var listsTask: Task<Void, Never>?
    /// The server said nothing about these; they wait for the next launch.
    var listsSkip: Set<MessageID> = []

    /// - Parameter account: from `Store.openAccount`.
    public init(store: Store, account: AccountID, backend: any MailBackend,
                configuration: EngineConfiguration = .init()) async throws {
        self.store = store
        self.account = account
        self.backend = backend
        self.configuration = configuration
        capabilities = backend.capabilities
        lateSendLimit = configuration.lateSendLimit
        try await store.prepare(account, capabilities: backend.capabilities)
        // There are no compose windows yet: drafts of the previous launch are closed.
        try await store.closeAllDrafts(account: account)
    }

    // MARK: - Life cycle

    /// Starts listening to the server and launches the first synchronization in the background. Returns at
    /// once; errors are visible in `status`.
    public func start() async throws {
        guard !isRunning else { return }
        isRunning = true
        // After stop() there may be actions left whose sending was cut short.
        try await store.prepare(account, capabilities: capabilities)
        guard isRunning else { return }
        // Subscribe before the first cursor, so as not to lose the changes in between.
        let events = backend.events()
        eventsTask = Task { [weak self] in
            for await event in events { await self?.handle(event) }
        }
        background { try await $0.refresh() }
        // Without waiting for the network: a conversation that is overdue is already on this Mac.
        kickSchedule()
    }

    /// Stops all background work and waits for it to finish: after returning, the engine does not touch the
    /// server or the database by itself. Unsent actions stay in the database until the next `start()`.
    public func stop() async {
        isRunning = false
        eventsTask?.cancel(); eventsTask = nil
        retryTask?.cancel(); retryTask = nil
        countsTask?.cancel(); countsTask = nil
        draftsTimer?.cancel(); draftsTimer = nil
        scheduleTimer?.cancel(); scheduleTimer = nil
        prefetchPlan?.cancel(); examineTask?.cancel()
        prefetchQueue = []; nearbyQueue = []
        let ahead = prefetching.values.map(\.task)
        for task in ahead { task.cancel() }
        listsTask?.cancel()
        let loads = bodyLoads.values.map(\.task)
        for task in loads { task.cancel() }
        // A loop: cancelled work may still start nested work while finishing.
        while !flights.isEmpty {
            let tasks = flights.values.flatMap { [$0.running, $0.queued].compactMap { $0 } }
            for task in tasks { task.cancel() }
            for task in tasks { _ = await task.result }
        }
        for task in loads { await task.value }
        for task in ahead { await task.value }
        await prefetchPlan?.value
        await examineTask?.value
        await listsTask?.value
        await saveTask?.value
        await saveUnsavedBodies()
        broadcaster.update { $0.isSyncing = false }
    }

    /// Full synchronization: changes in all opened containers, the container list, sending actions. Call it
    /// from a button, on wake from sleep, after signing in again. Simultaneous calls are coalesced.
    public func refresh() async throws {
        queuePause = nil
        try await coalesced(.cycle) { try await self.runCycle() }
    }

    /// The network is back: don't wait for the next automatic attempt.
    public func networkBecameAvailable() {
        consecutiveFailures = 0
        draftsPausedUntil = nil
        retryTask?.cancel(); retryTask = nil
        // The Mac may have been asleep.
        kickSchedule()
        guard isRunning, status.connection != .authenticationRequired else { return }
        background { try await $0.refresh() }
    }

    /// Work nobody waits for. If the engine is stopped before it begins, it is not performed. After its own
    /// `await`s the work must check `isRunning` itself before starting anything else.
    func background(_ work: @escaping @Sendable (isolated SyncEngine) async throws -> Void) {
        Task {
            guard isRunning else { return }
            try? await work(self)
        }
    }

    // MARK: - Status

    public nonisolated var status: EngineStatus { broadcaster.current }

    /// The current status and then every change. Each call is an independent stream.
    public nonisolated func statusUpdates() -> AsyncStream<EngineStatus> { broadcaster.subscribe() }

    /// New unread mail in Inbox, a portion per synchronization pass, oldest first. Each message comes once. The
    /// first load, older pages, search results, a rebuild and the user's own mail are not new mail. Each call is an
    /// independent stream; subscribe before `start()`.
    public nonisolated func newMail() -> AsyncStream<[MessageID]> { newMailBroadcaster.subscribe() }

    // MARK: - Clock and backend calls

    func tick() -> UInt64 {
        clock += 1
        return clock
    }

    /// A backend call: observes the pause the server asked for and reflects the result in `status`.
    func call<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            if let until = blockedUntil {
                let wait = until - .now
                if wait > configuration.maxInlineWait {
                    throw BackendError.rateLimited(retryAfter: Double(wait.components.seconds))
                }
                if wait > .zero { try await Task.sleep(for: wait) }
            }
            do {
                let result = try await operation()
                broadcaster.update { $0.connection = .online }
                return result
            } catch {
                switch Failure(error) {
                case let .rateLimited(after):
                    let wait = after ?? backoff(attempt)
                    blockedUntil = .now + wait
                    broadcaster.update { $0.connection = .rateLimited }
                    attempt += 1
                    if attempt <= 3, wait <= configuration.maxInlineWait { continue }
                case .offline: broadcaster.update { $0.connection = .offline }
                case .authentication: broadcaster.update { $0.connection = .authenticationRequired }
                case .cancelled, .transient, .permanent: break
                }
                throw error
            }
        }
    }

    func backoff(_ attempt: Int) -> Duration {
        min(configuration.retryBaseDelay * (1 << min(attempt, 16)), configuration.retryMaxDelay)
    }

    // MARK: - Coalescing requests

    /// At most one running and one pending execution per key. A request during an execution schedules the next
    /// one: the running one may have read the server before the event that caused the request.
    func coalesced(_ key: FlightKey, _ operation: @escaping @Sendable () async throws -> Void) async throws {
        if let flight = flights[key] {
            if let queued = flight.queued { return try await queued.value }
            let task = launch(key, after: flight.running, operation)
            flights[key]?.queued = task
            return try await task.value
        }
        let task = launch(key, after: nil, operation)
        flights[key] = Flight(running: task)
        try await task.value
    }

    /// At most one execution per key: a request during an execution waits for its result.
    func joined(_ key: FlightKey, _ operation: @escaping @Sendable () async throws -> Void) async throws {
        if let flight = flights[key] { return try await flight.running.value }
        let task = launch(key, after: nil, operation)
        flights[key] = Flight(running: task)
        try await task.value
    }

    private func launch(_ key: FlightKey, after previous: Task<Void, any Error>?,
                        _ operation: @escaping @Sendable () async throws -> Void) -> Task<Void, any Error> {
        Task {
            if let previous {
                _ = await previous.result
                if let queued = flights[key]?.queued { flights[key] = Flight(running: queued) }
            }
            // If the next execution has been scheduled meanwhile, the entry stays with it.
            defer { if flights[key]?.queued == nil { flights[key] = nil } }
            do {
                try Task.checkCancellation()
                try await operation()
            } catch {
                report(error)
                throw error
            }
        }
    }

    // MARK: - Errors and retries

    private func report(_ error: any Error) {
        switch Failure(error) {
        case .cancelled: return
        case .offline, .transient: scheduleRetry(after: nil)
        case .rateLimited: scheduleRetry(after: blockedUntil.map { $0 - .now })
        case .authentication, .permanent: break
        }
        broadcaster.update { $0.lastError = Failure.describe(error) }
    }

    private func scheduleRetry(after delay: Duration?) {
        guard isRunning, retryTask == nil else { return }
        let wait = max(delay ?? .zero, backoff(consecutiveFailures))
        consecutiveFailures += 1
        retryTask = Task { [weak self] in
            guard (try? await Task.sleep(for: wait)) != nil else { return }
            await self?.retry()
        }
    }

    private func retry() async {
        retryTask = nil
        guard isRunning, status.connection != .authenticationRequired else { return }
        try? await refresh()
    }

    func noteSuccess() {
        broadcaster.update { $0.lastError = nil; $0.lastSyncedAt = Date() }
        // Reading the server works but it does not accept actions: the pauses between attempts keep growing.
        guard queuePause != .serverTrouble else { return }
        queuePause = nil
        consecutiveFailures = 0
        retryTask?.cancel(); retryTask = nil
    }
}
