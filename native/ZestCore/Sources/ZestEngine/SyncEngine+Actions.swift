import Foundation
import ZestCore
import ZestStore

// The action queue.
//
// The path of an action: queued → sending → confirmed → (deleted). All this time the visible state of the
// message in the database equals "server + actions" (see MailTransaction), so responses the server assembled
// before performing the action don't undo it. confirmed is removed only when a synchronization STARTED after
// the confirmation has finished: it already contains the result. Refusal → failed: the action is no longer
// taken into account and the message returns to the server state.
extension SyncEngine {
    // MARK: - For the interface

    /// Performs an action. When the method returns, the database is already changed and the action is saved;
    /// sending goes on in the background.
    ///
    /// Throws `EngineError` if the action is impossible for this account; then nothing has changed. A refusal
    /// by the server comes later: the change is undone and the reason appears in `Store.failedActions(of:)`.
    public func perform(_ intent: MailIntent) async throws {
        let (action, messages) = try await resolve(intent)
        try await store.enqueue(action, messages: messages, account: account)
        kickQueue()
    }

    /// Retries an action the server refused.
    public func retryFailedAction(_ id: ActionID) async throws {
        guard let failed = try await store.failedAction(id, account: account) else { return }
        try await store.dismissFailedAction(id)
        try await store.enqueue(failed.action, messages: [failed.messageID], account: account)
        kickQueue()
    }

    /// Sends everything accumulated and waits for completion. Needed, for example, before quitting the app.
    public func sendPendingActions() async throws {
        try await coalesced(.queue) { try await self.drainQueue() }
    }

    private func resolve(_ intent: MailIntent) async throws -> (MessageAction, [MessageID]) {
        let mailboxes = try await store.mailboxes(of: account).fetch()
        func require(_ role: MailboxRole) throws {
            guard mailboxes.contains(where: { $0.role == role }) else { throw EngineError.noMailbox(role) }
        }
        func target(_ id: MailboxID) throws -> MailboxItem {
            guard let mailbox = mailboxes.first(where: { $0.id == id }) else { throw EngineError.invalidTarget }
            // "All Mail" is a computed container, nothing can be put into it.
            if capabilities.containerKind == .labels, mailbox.role == .all { throw EngineError.invalidTarget }
            return mailbox
        }
        switch intent {
        case let .setRead(ids, value): return (.setRead(value), ids)
        case let .setFlagged(ids, value): return (.setFlagged(value), ids)
        case let .archive(ids):
            try require(capabilities.containerKind == .folders ? .archive : .inbox)
            return (.archive, ids)
        case let .trash(ids):
            try require(.trash)
            return (.trash, ids)
        case let .move(ids, id):
            let mailbox = try target(id)
            if mailbox.role == .trash { return (.trash, ids) }
            if capabilities.containerKind == .labels, mailbox.role == .flagged { return (.setFlagged(true), ids) }
            return (.move(to: id), ids)
        case let .addLabel(ids, id):
            guard capabilities.customLabels else { throw EngineError.labelsNotSupported }
            switch try target(id).role {
            case .flagged: return (.setFlagged(true), ids)
            case .trash: return (.trash, ids)
            default: return (.addLabel(id), ids)
            }
        case let .removeLabel(ids, id):
            guard capabilities.customLabels else { throw EngineError.labelsNotSupported }
            return (try target(id).role == .flagged ? .setFlagged(false) : .removeLabel(id), ids)
        }
    }

    // MARK: - Sending

    func kickQueue() {
        guard isRunning, queuePause == nil, status.connection != .authenticationRequired else { return }
        background { engine in
            guard try await engine.store.hasUnsentActions(account: engine.account), engine.isRunning else { return }
            try await engine.sendPendingActions()
        }
    }

    private func drainQueue() async throws {
        do {
            try await sendAll()
            queuePause = nil
        } catch {
            switch Failure(error) {
            case .offline: queuePause = .offline
            case .transient, .rateLimited: queuePause = .serverTrouble
            case .authentication, .cancelled, .permanent: break
            }
            throw error
        }
        // Server counters were not accepted while sending was in progress.
        requestMailboxRefresh()
    }

    private func sendAll() async throws {
        var scopes: [StoredScope] = []
        while true {
            try Task.checkCancellation()
            if let outgoing = try await store.takeActions(account: account, limit: configuration.actionBatchSize) {
                for scope in try await send(outgoing) where !scopes.contains(scope) { scopes.append(scope) }
            } else if !scopes.isEmpty {
                // Confirm the result. In folder mode this also brings the new ids of moved messages, without
                // which further actions on them cannot be sent, so after that we look at the queue again.
                let confirmed = scopes
                scopes = []
                for scope in confirmed { try await syncScope(scope) }
            } else {
                return
            }
        }
    }

    /// Sends a batch. Returns the scopes that are now worth reading. Throws if sending should be interrupted;
    /// by then the actions are already back in the queue.
    private func send(_ outgoing: OutgoingActions) async throws -> [StoredScope] {
        isSending = true
        defer { isSending = false }
        do {
            let mutation = try await prepare(outgoing)
            try await call { [backend] in try await backend.apply(mutation) }
        } catch {
            return try await handleSendFailure(outgoing, error)
        }
        // The mark comes right after the response: any synchronization started later sees the result.
        let now = tick()
        for item in outgoing.items {
            confirmedAt[item.id] = now
            serverFailures[item.id] = nil
        }
        note(outgoing.items.map(\.remoteID))
        stateEpoch += 1
        try await store.confirm(outgoing, account: account)

        if capabilities.syncScope == .account { return [.account] }
        let ids = Set(outgoing.items.map(\.id))
        let mailboxes = Set(try await store.confirmedActions(of: account).filter { ids.contains($0.id) }.flatMap(\.mailboxes))
        return try await store.trackedScopes(of: account).filter { scope in
            if case let .mailbox(id) = scope { mailboxes.contains(id) } else { true }
        }
    }

    private func handleSendFailure(_ outgoing: OutgoingActions, _ error: any Error) async throws -> [StoredScope] {
        switch Failure(error) {
        case .offline, .cancelled:
            try await store.requeue(outgoing, neverSent: false)
            throw error
        case .rateLimited, .authentication:
            try await store.requeue(outgoing, neverSent: true)
            throw error
        case .transient:
            for item in outgoing.items { serverFailures[item.id, default: 0] += 1 }
            var rest = outgoing
            rest.items = outgoing.items.filter { serverFailures[$0.id, default: 0] < configuration.maxActionAttempts }
            let exhausted = outgoing.items.filter { serverFailures[$0.id, default: 0] >= configuration.maxActionAttempts }
            if !exhausted.isEmpty {
                for item in exhausted { serverFailures[item.id] = nil }
                try await store.fail(exhausted, failure: .init(
                    code: .serverError, message: "The mail server kept failing to do this. Try again later."), account: account)
            }
            // The outcome is unknown: the server may have done it. Reading the scope will show how things
            // really are.
            guard !rest.items.isEmpty else { return try await store.trackedScopes(of: account) }
            try await store.requeue(rest, neverSent: false)
            throw error
        case let .permanent(failure):
            guard outgoing.items.count > 1 else {
                try await store.fail(outgoing.items, failure: failure, account: account)
                return []
            }
            // A single message of the batch may be to blame: the others must not suffer.
            var scopes: [StoredScope] = []
            for (index, item) in outgoing.items.enumerated() {
                do {
                    scopes += try await send(OutgoingActions(action: outgoing.action, items: [item]))
                } catch {
                    let rest = OutgoingActions(action: outgoing.action, items: Array(outgoing.items[(index + 1)...]))
                    try await store.requeue(rest, neverSent: false)
                    throw error
                }
            }
            return scopes
        }
    }

    /// Translates an action into the backend's language.
    private func prepare(_ outgoing: OutgoingActions) async throws -> Mutation {
        let ids = outgoing.items.map(\.remoteID)
        func remote(_ id: MailboxID) async throws -> RemoteMailboxID {
            guard let remote = try await store.remoteID(of: id, account: account) else { throw BackendError.notFound }
            return remote
        }
        if capabilities.syncScope == .mailbox, let target = try await destination(of: outgoing.action) {
            // Start watching the target folder BEFORE the move: then its `changes` will bring the new message
            // id even if the folder was never opened.
            try await ensureCursor(.mailbox(target))
        }
        switch outgoing.action {
        case let .setRead(value): return .setRead(ids, value)
        case let .setFlagged(value): return .setFlagged(ids, value)
        case .archive: return .archive(ids)
        case .trash: return .trash(ids)
        case let .move(target): return .move(ids, to: try await remote(target))
        case let .addLabel(label): return .addToMailbox(ids, try await remote(label))
        case let .removeLabel(label): return .removeFromMailbox(ids, try await remote(label))
        }
    }

    private func destination(of action: MessageAction) async throws -> MailboxID? {
        switch action {
        case .archive:
            guard capabilities.containerKind == .folders else { return nil }
            return try await store.mailbox(of: account, role: .archive).fetch()?.id
        case .trash: return try await store.mailbox(of: account, role: .trash).fetch()?.id
        case let .move(target): return target
        case .setRead, .setFlagged, .addLabel, .removeLabel: return nil
        }
    }
}
