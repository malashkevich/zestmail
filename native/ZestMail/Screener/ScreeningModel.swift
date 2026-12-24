import Foundation
import Observation
import ZestCore
import ZestEngine
import ZestStore

/// What a mailbox does with arriving mail (`StorePolicy`): blocked senders, muted conversations, who waits in the Screener,
/// notifications by sender. Read from the database; the changes are methods of `MailSession`.
@Observable @MainActor
final class ScreeningModel {
    /// What to ask before a sender is blocked.
    enum Question: Equatable {
        /// There is mail from them in Inbox.
        case cleanUp([SenderKey], messages: Int)
        /// Leaving the list takes a message, or a request to an address nobody vouches for.
        case unsubscribe(ScreenedSender, destination: String, byMessage: Bool)
    }

    private(set) var policy = MailPolicy()
    private(set) var mutedThreads: Set<ThreadID> = []
    /// Newest first.
    private(set) var waiting: [ScreenedSender] = []
    /// The Screener has been opened. Choosing a mailbox closes it.
    var isOpen = false
    var question: Question?
    /// The server can block senders by itself.
    private(set) var blocksOnServer = false
    private(set) var filterProblem: FilterStatus.Problem?

    private let store: Store
    private let engine: SyncEngine
    private let account: AccountID
    private var tasks: [Task<Void, Never>] = []
    private var filters: FilterEngine?
    private var filterTask: Task<Void, Never>?
    private var bodiesTask: Task<Void, Never>?
    /// Messages whose bodies have been asked for: only a loaded body tells how to unsubscribe.
    private var asked: Set<MessageID> = []

    init(store: Store, engine: SyncEngine, account: AccountID) {
        self.store = store; self.engine = engine; self.account = account
    }

    func start() {
        guard tasks.isEmpty else { return }
        observe(store.mailPolicy(of: account)) { $0.policy = $1 }
        observe(store.mutedThreads(of: account)) { $0.mutedThreads = $1 }
        observe(store.screenedSenders(of: account)) { model, waiting in
            model.waiting = waiting
            model.loadBodies()
        }
    }

    private func observe<Value: Sendable>(_ query: StoreQuery<Value>, _ apply: @escaping @MainActor (ScreeningModel, Value) -> Void) {
        // At once: what waits in the Screener must be there in the first frame.
        if let value = try? query.fetchNow() { apply(self, value) }
        tasks.append(Task { [weak self] in
            do {
                for try await value in query.values {
                    guard let self, !Task.isCancelled else { return }
                    apply(self, value)
                }
            } catch {}
        })
    }

    /// - Parameter backend: nil: the server cannot block senders, or the mailbox is signed out.
    func attach(_ backend: (any FilterBackend)?) {
        detach()
        guard let backend else { return }
        let engine = FilterEngine(store: store, account: account, backend: backend)
        filters = engine
        blocksOnServer = true
        filterTask = Task { [weak self] in
            for await status in engine.statuses() {
                guard let self, !Task.isCancelled else { return }
                self.filterProblem = status.problem
            }
        }
        Task { await engine.start() }
    }

    private func detach() {
        filterTask?.cancel()
        filterProblem = nil
        blocksOnServer = false
        if let filters { Task { await filters.stop() } }
        filters = nil
    }

    func cancel() {
        for task in tasks { task.cancel() }
        bodiesTask?.cancel()
        detach()
    }

    private func loadBodies() {
        guard bodiesTask == nil else { return }
        let missing = waiting.prefix(20).filter { $0.unsubscribe == nil && !asked.contains($0.latest.id) }.map(\.latest.id)
        guard !missing.isEmpty else { return }
        asked.formUnion(missing)
        bodiesTask = Task { [weak self, engine] in
            // Without the network the button is simply not offered.
            for id in missing where !Task.isCancelled { try? await engine.loadBody(id) }
            guard let self, !Task.isCancelled else { return }
            self.bodiesTask = nil
            self.loadBodies()
        }
    }
}
