import Foundation
import ZestCore
import ZestMime
import ZestStore

/// What the address book and the sender's addresses of one account are doing. Lives in memory.
public struct PeopleStatus: Sendable, Equatable {
    public enum Problem: Sendable, Equatable {
        /// No network. The engine retries by itself.
        case offline
        /// The account is signed in without this access. Signing in again grants it.
        case accessNeeded
        /// The provider has the service switched off for this app or this user; the text is the provider's.
        case unavailable(String)
        /// A new sign-in is needed.
        case signInNeeded
        /// Anything else, a text for display. The engine retries by itself.
        case failed(String)

        /// nil: the work was cancelled, which is not a problem.
        init?(_ error: any Error) {
            switch error {
            case is CancellationError: return nil
            case PeopleError.accessNotGranted: self = .accessNeeded
            case let PeopleError.serviceUnavailable(message): self = .unavailable(message)
            case BackendError.offline: self = .offline
            case BackendError.authenticationRequired: self = .signInNeeded
            case BackendError.rateLimited: self = .failed("The server asked to slow down.")
            default: self = .failed("The server isn’t responding properly. Trying again soon.")
            }
        }
    }
    public var isSyncing = false
    /// nil after a success, and when the account has no address book.
    public var contactsProblem: Problem?
    public var identitiesProblem: Problem?
    public var lastSyncedAt: Date?
    public init() {}
}

/// Keeps the address book, the sender's addresses and the owner's name and photo of one account in the database up to date.
/// They are only read: what the user changes stays in `Store`. An account may have any of the parts or none.
///
/// Life cycle: `init` → `start()` → … → `stop()`.
public actor PeopleEngine {
    public nonisolated let store: Store
    public nonisolated let account: AccountID
    private let identities: (any IdentityBackend)?
    private let profile: (any ProfileBackend)?
    private let contacts: (any ContactsBackend)?
    private let pollInterval: Duration
    /// Without a network, how soon to try again.
    private let offlineInterval: Duration
    private nonisolated let broadcaster = Broadcaster(PeopleStatus())
    private var loop: Task<Void, Never>?
    private var running: Task<Void, Never>?

    public init(store: Store, account: AccountID, identities: (any IdentityBackend)?, profile: (any ProfileBackend)? = nil,
                contacts: (any ContactsBackend)?, pollInterval: Duration = .seconds(1800), offlineInterval: Duration = .seconds(60)) {
        self.store = store; self.account = account; self.identities = identities; self.profile = profile; self.contacts = contacts
        self.pollInterval = pollInterval; self.offlineInterval = offlineInterval
    }

    public nonisolated var status: PeopleStatus { broadcaster.current }
    /// The current status and every change of it.
    public nonisolated func statuses() -> AsyncStream<PeopleStatus> { broadcaster.subscribe() }

    /// Synchronizes now and then keeps doing it. Returns at once.
    public func start() {
        guard loop == nil, identities != nil || profile != nil || contacts != nil else { return }
        let pause = pollInterval, offlinePause = offlineInterval
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let status = self?.status
                let isOffline = status?.contactsProblem == .offline || status?.identitiesProblem == .offline
                do { try await Task.sleep(for: isOffline ? offlinePause : pause) } catch { return }
            }
        }
    }

    /// Stops and waits for the work in progress to finish.
    public func stop() async {
        loop?.cancel(); loop = nil
        running?.cancel()
        await running?.value
    }

    /// Synchronizes now. Simultaneous calls share one pass. Errors are in `status`.
    public func refresh() async {
        if let running { return await running.value }
        let task = Task { await pass() }
        running = task
        await task.value
        if running == task { running = nil }
    }

    private func pass() async {
        broadcaster.update { $0.isSyncing = true }
        defer { broadcaster.update { $0.isSyncing = false } }
        // One part must not stop the other: they need different permissions.
        var identitiesProblem: PeopleStatus.Problem?, contactsProblem: PeopleStatus.Problem?
        do { try await syncIdentities() } catch { identitiesProblem = PeopleStatus.Problem(error) }
        // Mail works without it, so a failure is not a problem to show: what is known stays, the next pass asks again.
        try? await syncProfile()
        for list in contacts?.lists ?? [] {
            do { try await sync(list) } catch { contactsProblem = contactsProblem ?? PeopleStatus.Problem(error) }
        }
        guard !Task.isCancelled else { return }
        let problems = (identitiesProblem, contactsProblem)
        broadcaster.update {
            ($0.identitiesProblem, $0.contactsProblem) = problems
            if problems == (nil, nil) { $0.lastSyncedAt = Date() }
        }
    }

    private func syncIdentities() async throws {
        guard let identities else { return }
        let list = try await identities.listIdentities()
        try Task.checkCancellation()
        // An empty answer cannot be true: there is always the account's own address.
        guard !list.isEmpty else { return }
        try await store.replaceServerIdentities(list.map { item in
            var item = item
            item.signatureHTML = item.signatureHTML.flatMap(MessageSignature.sanitized)
            return item
        }, account: account)
    }

    private func syncProfile() async throws {
        guard let found = try await profile?.profile() else { return }
        try Task.checkCancellation()
        try await store.updateServerProfile(found, account: account)
    }

    private func sync(_ list: ContactList) async throws {
        guard let contacts else { return }
        var cursor = try await store.contactCursor(of: list, account: account)
        var changes = try await contacts.changes(in: list, since: cursor)
        if changes.resetRequired {
            cursor = nil
            changes = try await contacts.changes(in: list, since: nil)
            guard !changes.resetRequired else { throw BackendError.server(status: 0, message: "The address book cannot be read") }
        }
        try Task.checkCancellation()
        try await store.applyContacts(changes, in: list, isFull: cursor == nil, account: account)
    }
}
