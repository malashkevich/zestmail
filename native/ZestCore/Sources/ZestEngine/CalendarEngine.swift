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
    }

    public var isSyncing = false
    /// The outcome of the last synchronization; nil after a success.
    public var problem: Problem?
    public var lastSyncedAt: Date?
    public init() {}
}

/// Keeps the calendars of one account in the database up to date. Reading only: the interface learns about events
/// from `Store`, and about trouble from `statuses()`.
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
    private var running: Task<Void, Never>?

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
        loop = Task { [weak self] in
            while !Task.isCancelled {
                // After a refusal that a retry cannot cure, wait for `refresh()`.
                if self?.status.problem?.isBlocking != true { await self?.refresh() }
                do { try await Task.sleep(for: pause) } catch { return }
            }
        }
    }

    /// Stops and waits for the work in progress to finish.
    public func stop() async {
        loop?.cancel(); loop = nil
        running?.cancel()
        await running?.value
        broadcaster.update { $0.isSyncing = false }
    }

    /// Synchronizes now: the list of calendars, then the events of each. Simultaneous calls share one pass. Errors
    /// are in `status`.
    public func refresh() async {
        if let running { return await running.value }
        let task = Task { await self.synchronize() }
        running = task
        await task.value
        running = nil
    }

    private func synchronize() async {
        broadcaster.update { $0.isSyncing = true }
        do {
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
            let problem = Self.problem(error)
            broadcaster.update { $0.isSyncing = false; if let problem { $0.problem = problem } }
        }
    }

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

    /// nil: the pass was cancelled, which is not a problem.
    private static func problem(_ error: any Error) -> CalendarStatus.Problem? {
        switch error {
        case is CancellationError: nil
        case CalendarError.accessNotGranted: .accessNeeded
        case let CalendarError.serviceUnavailable(message): .unavailable(message)
        case BackendError.offline: .offline
        case BackendError.authenticationRequired: .signInNeeded
        case BackendError.rateLimited: .failed("The calendar service asked to slow down.")
        default: .failed("The calendar service isn’t responding properly. Trying again soon.")
        }
    }
}
