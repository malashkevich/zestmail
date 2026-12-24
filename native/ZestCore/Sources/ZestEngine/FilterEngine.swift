import Foundation
import ZestCore
import ZestStore

/// Whether the server blocks what is blocked here. Lives in memory.
public struct FilterStatus: Sendable, Equatable {
    public enum Problem: Sendable, Equatable {
        /// No network. The engine retries by itself.
        case offline
        /// The account is signed in without this access. Signing in again grants it.
        case accessNeeded
        /// The provider has the service switched off for this app or this user; the text is the provider's.
        case unavailable(String)
        case signInNeeded
        /// A text for display. The engine retries by itself.
        case failed(String)
    }
    /// nil after a success, and while nobody is blocked.
    public var problem: Problem?
    public init() {}
}

/// Keeps the filters on the server the same as the blocked senders in the database. Until a filter is there, and for
/// senders the server cannot block, the policy of this Mac does the work.
public actor FilterEngine {
    private let store: Store
    private let account: AccountID
    private let backend: any FilterBackend
    private let retryInterval: Duration
    private nonisolated let broadcaster = Broadcaster(FilterStatus())
    private var loop: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var running: Task<Void, Never>?

    public init(store: Store, account: AccountID, backend: any FilterBackend, retryInterval: Duration = .seconds(300)) {
        self.store = store; self.account = account; self.backend = backend; self.retryInterval = retryInterval
    }

    public nonisolated var status: FilterStatus { broadcaster.current }
    public nonisolated func statuses() -> AsyncStream<FilterStatus> { broadcaster.subscribe() }
    /// Whether the server can block this sender.
    public nonisolated func canBlock(_ sender: SenderKey) -> Bool { backend.canBlock(sender) }

    /// Follows the database. Returns at once.
    public func start() {
        guard loop == nil else { return }
        let changes = store.filterWork(of: account)
        loop = Task { [weak self] in
            // Without the database there is nothing to keep in order.
            do { for try await _ in changes.values { await self?.sync() } } catch {}
        }
    }

    public func stop() async {
        loop?.cancel(); retry?.cancel(); running?.cancel()
        await running?.value
        loop = nil; retry = nil
    }

    /// Simultaneous calls follow one another. Errors are in `status`.
    public func sync() async {
        let previous = running
        let task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await pass()
        }
        running = task
        await task.value
    }

    private func pass() async {
        retry?.cancel(); retry = nil
        do {
            let work = try await store.filterWork(of: account).fetch()
            for filter in work.stale {
                try await backend.removeFilter(filter.id)
                try await store.forgetFilter(filter.id, account: account)
            }
            for key in work.missing where backend.canBlock(key) {
                let id = try await backend.block(key, to: work.place)
                // Even if the sender has been unblocked meanwhile: the next pass removes it.
                try await store.saveFilter(id, for: key, place: work.place, account: account)
            }
            broadcaster.update { $0.problem = nil }
        } catch is CancellationError {
        } catch {
            let problem = Self.problem(error)
            broadcaster.update { $0.problem = problem }
            // Signing in again makes a new engine.
            if problem == .accessNeeded || problem == .signInNeeded { return }
            let pause = retryInterval
            retry = Task { [weak self] in
                guard (try? await Task.sleep(for: pause)) != nil else { return }
                await self?.retryNow()
            }
        }
    }

    private func retryNow() async {
        retry = nil
        await sync()
    }

    private static func problem(_ error: any Error) -> FilterStatus.Problem {
        switch error {
        case FilterError.accessNotGranted: .accessNeeded
        case let FilterError.serviceUnavailable(message): .unavailable(message)
        case BackendError.offline: .offline
        case BackendError.authenticationRequired: .signInNeeded
        default: .failed(Failure.describe(error))
        }
    }
}
