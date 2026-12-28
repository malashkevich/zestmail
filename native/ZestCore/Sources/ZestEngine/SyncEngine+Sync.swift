import Foundation
import ZestCore
import ZestStore

// Synchronization: containers, changes by cursor, pages, rebuild.
extension SyncEngine {
    // MARK: - For the interface

    /// The user opened a container. The first time, loads the top page and starts watching for changes; after
    /// that, only catches up. What is already in the database can be shown without waiting.
    public func open(_ mailbox: MailboxID) async throws {
        if viewedMailbox != mailbox {
            viewedMailbox = mailbox
            // Bodies of the mailbox the user has left are not needed any more.
            nearbyQueue = []
            schedulePrefetch()
        }
        try await load(mailbox)
    }

    /// The same without the user: nobody is looking at the container.
    private func load(_ mailbox: MailboxID) async throws {
        try await joined(.open(mailbox)) { try await self.openOnce(mailbox) }
    }

    /// Loads the next page of older messages.
    /// - Returns: false if there are no older messages. `Store.paging(of:)` shows the same.
    @discardableResult
    public func loadMore(_ mailbox: MailboxID) async throws -> Bool {
        try await joined(.more(mailbox)) { try await self.loadMoreOnce(mailbox) }
        schedulePrefetch()
        return try await !store.storedPaging(of: mailbox).reachedEnd
    }

    // MARK: - Full pass

    func runCycle() async throws {
        broadcaster.update { $0.isSyncing = true }
        defer { broadcaster.update { $0.isSyncing = false } }
        let started = tick(), startedDate = Date(), scheduleDate = configuration.now()
        // Outgoing messages don't wait for the synchronization to finish.
        kickDrafts()

        if try await store.mailboxMap(of: account).isEmpty { try await refreshMailboxes() }
        switch capabilities.syncScope {
        case .account: try await syncScope(.account)
        case .mailbox:
            for scope in try await store.trackedScopes(of: account) { try await syncScope(scope) }
        }
        for role in configuration.eagerRoles {
            guard let mailbox = try await store.mailbox(of: account, role: role).fetch() else { continue }
            if try await !store.storedPaging(of: mailbox.id).firstPageLoaded { try await load(mailbox.id) }
        }
        // After the changes: the server's counters refer to a state that is already in the database.
        try await refreshMailboxes()
        // All scopes were read after `started`: whatever disappeared earlier and was not found is gone.
        try await settle(before: started) { _ in true }
        try await store.purgeLost(before: startedDate, account: account)
        noteSuccess()
        syncedAsOf = scheduleDate
        kickSchedule()
        kickQueue()
        schedulePrefetch()
    }

    func handle(_ event: BackendEvent) async {
        guard isRunning, status.connection != .authenticationRequired, case let .changed(scope) = event else { return }
        // There is no separate event about the containers themselves, so we reread them too (no more often than
        // configured).
        requestMailboxRefresh()
        switch (scope, capabilities.syncScope) {
        case (_, .account):
            background { try await $0.syncScope(.account) }
        case (.account, .mailbox):
            background { try await $0.refresh() }
        case let (.mailbox(remote), .mailbox):
            guard let id = try? await store.mailboxMap(of: account)[remote],
                  (try? await store.cursor(of: .mailbox(id), account: account)) != nil else { return }
            background { try await $0.syncScope(.mailbox(id)) }
        }
    }

    // MARK: - Containers

    func refreshMailboxes() async throws {
        try await coalesced(.mailboxes) { try await self.refreshMailboxesOnce() }
    }

    private func refreshMailboxesOnce() async throws {
        for _ in 0..<3 {
            let epoch = stateEpoch, wasSending = isSending
            let list = try await call { [backend] in try await backend.listMailboxes() }
            // The state may have changed while the response was on its way; then it is unclear whether the
            // counters include that.
            let isFresh = epoch == stateEpoch && !wasSending && !isSending
            try await store.replaceMailboxes(list, account: account, updateCounts: isFresh)
            lastMailboxRefresh = .now
            if isFresh { return }
        }
        requestMailboxRefresh()
    }

    /// Reread the containers soon, but no more often than `mailboxRefreshInterval`.
    func requestMailboxRefresh() {
        guard isRunning, countsTask == nil else { return }
        let wait = lastMailboxRefresh.map { $0 + configuration.mailboxRefreshInterval - .now } ?? .zero
        countsTask = Task { [weak self] in
            // A small pause even without the interval: more changes usually follow.
            guard (try? await Task.sleep(for: max(wait, .milliseconds(20)))) != nil else { return }
            await self?.runRequestedMailboxRefresh()
        }
    }

    private func runRequestedMailboxRefresh() async {
        countsTask = nil
        guard isRunning else { return }
        try? await refreshMailboxes()
    }

    /// A message can refer to a container we don't know about yet.
    func ensureMailboxes(for headers: [RemoteHeader]) async throws {
        let known = try await store.mailboxMap(of: account)
        if headers.contains(where: { $0.mailboxes.contains { known[$0] == nil } }) { try await refreshMailboxes() }
    }

    // MARK: - Changes of a scope

    func syncScope(_ scope: StoredScope) async throws {
        try await coalesced(.scope(scope)) { try await self.syncScopeOnce(scope) }
    }

    /// nil means the container no longer exists.
    private func remoteScope(_ scope: StoredScope) async throws -> SyncScope? {
        switch scope {
        case .account: .account
        case let .mailbox(id): try await store.remoteID(of: id, account: account).map(SyncScope.mailbox)
        }
    }

    /// The "now" cursor, if there is none yet. From this moment no changes of the scope are lost.
    func ensureCursor(_ scope: StoredScope) async throws {
        guard try await store.cursor(of: scope, account: account) == nil else { return }
        guard let remote = try await remoteScope(scope) else { throw BackendError.notFound }
        let limit = configuration.changesLimit
        let batch = try await call { [backend] in try await backend.changes(in: remote, since: nil, limit: limit) }
        try await store.setCursor(batch.nextCursor, of: scope, account: account)
    }

    private func syncScopeOnce(_ scope: StoredScope) async throws {
        let started = tick(), startedDate = Date()
        guard let remote = try await remoteScope(scope) else { return }
        guard var cursor = try await store.cursor(of: scope, account: account) else { return try await ensureCursor(scope) }
        if newcomers[scope] == nil, let since = try await store.cursorDate(of: scope, account: account) {
            newcomers[scope] = (since, [])
        }
        var changed = false, wasRebuilt = false
        let limit = configuration.changesLimit
        do {
            while true {
                try Task.checkCancellation()
                guard let batch = try await readChanges(remote, since: cursor, limit: limit), !batch.resetRequired else {
                    // The second time in a row: the server does not accept even its own new cursor. Don't loop.
                    guard !wasRebuilt else { throw BackendError.server(status: 0, message: "Cursor rejected") }
                    cursor = try await rebuild(scope, remote: remote)
                    changed = true
                    wasRebuilt = true
                    continue
                }
                let hasContent = !batch.upserts.isEmpty || !batch.removals.isEmpty
                if hasContent {
                    try await ensureMailboxes(for: batch.upserts)
                    note(batch.upserts.map(\.id) + batch.removals)
                    stateEpoch += 1
                    changed = true
                }
                if hasContent || batch.nextCursor != cursor {
                    let inserted = try await store.apply(batch, scope: scope, account: account)
                    newcomers[scope]?.ids += inserted
                }
                if !batch.hasMore || batch.nextCursor == cursor { break }
                cursor = batch.nextCursor
            }
        } catch BackendError.notFound {
            // The container was deleted or renamed.
            newcomers[scope] = nil
            return try await refreshMailboxes()
        }
        // The scope has been read completely.
        var isHeld = false
        if let new = newcomers.removeValue(forKey: scope) {
            isHeld = try await store.screens(anyOf: new.ids, account: account)
            newMailBroadcaster.announce(try await store.newMail(among: new.ids, since: new.since, account: account))
        }
        try await settle(before: started) { action in
            switch scope {
            case .account: true
            case let .mailbox(id): action.mailboxes.contains(id)
            }
        }
        if case let .mailbox(id) = scope { try await store.separateTwins(in: id, before: startedDate) }
        // New message ids that actions were waiting for may have appeared.
        kickQueue()
        if changed {
            // Somebody may have replied to a snoozed conversation.
            kickSchedule()
            // What waits in the Screener is subtracted from the server's counter of Inbox at once, so the counter must not
            // be older than that mail.
            if isHeld { background { try await $0.refreshMailboxes() } } else { requestMailboxRefresh() }
            schedulePrefetch()
        } else if prefetchInterrupted {
            schedulePrefetch()
        }
    }

    /// nil means the server did not understand the cursor; the cure is the same as for a stale one.
    private func readChanges(_ scope: SyncScope, since cursor: SyncCursor, limit: Int) async throws -> ChangeBatch? {
        do {
            return try await call { [backend] in try await backend.changes(in: scope, since: cursor, limit: limit) }
        } catch BackendError.server(status: 400, message: _) {
            return nil
        }
    }

    /// A read started at `started` has finished: actions confirmed earlier no longer need protection from stale
    /// responses.
    private func settle(before started: UInt64, where isCovered: (ConfirmedAction) -> Bool) async throws {
        let settled = try await store.confirmedActions(of: account)
            .filter { confirmedAt[$0.id, default: 0] < started && isCovered($0) }
        try await store.settle(settled.map(\.id), account: account)
        for action in settled { confirmedAt[action.id] = nil }
    }

    // MARK: - Rebuild

    /// The cursor is stale: take a new one and reconcile what is loaded with fresh pages. Returns the new
    /// cursor.
    private func rebuild(_ scope: StoredScope, remote: SyncScope) async throws -> SyncCursor {
        let started = Date(), limit = configuration.changesLimit, pageSize = configuration.pageSize
        let cursor = try await call { [backend] in
            try await backend.changes(in: remote, since: nil, limit: limit).nextCursor
        }
        var loaded = try await store.loadedMailboxes(of: account)
        if case let .mailbox(id) = scope { loaded = loaded.filter { $0.id == id } }
        var snapshots: [MailboxSnapshot] = []
        for mailbox in loaded {
            guard let remoteID = try await store.remoteID(of: mailbox.id, account: account) else { continue }
            var headers: [RemoteHeader] = []
            var token: PageToken?
            for _ in 0..<max(configuration.rebuildPageLimit, 1) {
                let next = token
                let page: HeaderPage
                do {
                    page = try await call { [backend] in try await backend.page(of: remoteID, before: next, limit: pageSize) }
                } catch BackendError.notFound where scope == .account {
                    // One label was deleted; the others still have to be reconciled. The list refresh will
                    // remove it.
                    break
                }
                headers += page.headers
                token = page.nextToken
                if token == nil || headers.count >= mailbox.messageCount { break }
            }
            snapshots.append(MailboxSnapshot(mailbox: mailbox.id, headers: headers, nextToken: token))
        }
        try await ensureMailboxes(for: snapshots.flatMap(\.headers))
        rebuilds += 1
        stateEpoch += 1
        try await store.rebuild(scope, from: snapshots, cursor: cursor, started: started, account: account)
        return cursor
    }

    // MARK: - Pages

    private func openOnce(_ mailbox: MailboxID) async throws {
        let scope: StoredScope = capabilities.syncScope == .account ? .account : .mailbox(mailbox)
        // First the cursor, then the page: everything that happens between them will come as changes.
        let isNew = try await store.cursor(of: scope, account: account) == nil
        try await ensureCursor(scope)
        if try await !store.storedPaging(of: mailbox).firstPageLoaded {
            try await loadPage(mailbox, token: nil)
            schedulePrefetch()
        }
        if !isNew, capabilities.syncScope == .mailbox { try await syncScope(scope) }
    }

    private func loadMoreOnce(_ mailbox: MailboxID) async throws {
        var paging = try await store.storedPaging(of: mailbox)
        guard paging.firstPageLoaded else { return try await load(mailbox) }
        // A page may consist of already known messages (they came as changes): then take the next one.
        for _ in 0..<20 {
            if paging.reachedEnd { return }
            do {
                if try await loadPage(mailbox, token: paging.nextToken) > 0 { return }
            } catch BackendError.server(status: 400..<500, message: _) where paging.nextToken != nil {
                // The token has expired. Start from the beginning, familiar pages will be skipped.
                try await store.restartPaging(of: mailbox)
            }
            paging = try await store.storedPaging(of: mailbox)
        }
    }

    /// Returns how many messages on the page were new. A page requested before a rebuild is requested again.
    @discardableResult
    private func loadPage(_ mailbox: MailboxID, token: PageToken?) async throws -> Int {
        var token = token
        while true {
            if let inserted = try await tryLoadPage(mailbox, token: token) { return inserted }
            token = try await store.storedPaging(of: mailbox).nextToken
        }
    }

    private func tryLoadPage(_ mailbox: MailboxID, token: PageToken?) async throws -> Int? {
        guard let remote = try await store.remoteID(of: mailbox, account: account) else { throw StoreError.mailboxNotFound }
        let started = tick(), limit = configuration.pageSize, generation = rebuilds
        pageFetches += 1
        defer {
            pageFetches -= 1
            if pageFetches == 0 { touched = [:] }
        }
        let page = try await call { [backend] in try await backend.page(of: remote, before: token, limit: limit) }
        try await ensureMailboxes(for: page.headers)
        guard generation == rebuilds else { return nil }
        // While the page was on its way, we may have learned something newer about some messages.
        let newer = Set(touched.filter { $0.value > started }.keys)
        let added = try await store.apply(page, mailbox: mailbox, requested: token, account: account, skipping: newer)
        // The policy may have dealt with some of them.
        kickQueue()
        return added
    }

    /// Remember that what we know about these messages is fresher than any page requested before this moment.
    func note(_ ids: [RemoteMessageID]) {
        guard pageFetches > 0 else { return }
        let now = tick()
        for id in ids { touched[id] = now }
    }
}
