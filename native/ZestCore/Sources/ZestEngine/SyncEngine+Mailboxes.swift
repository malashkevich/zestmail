import Foundation
import ZestCore
import ZestStore

/// Folders and labels made by the user. Unlike actions on messages these do not wait in the queue: they need the server
/// right away, and throw if it cannot be reached.
extension SyncEngine {
    /// Creates a folder or a label. Returns when it is in the database.
    /// - Parameter parent: one the user has made; nil for the top level.
    @discardableResult
    public func createMailbox(named name: String, in parent: MailboxID? = nil) async throws -> MailboxID {
        let mailboxes = try await editableMailboxes()
        var remoteParent: RemoteMailboxID?
        if let parent {
            guard mailboxes.contains(where: { $0.id == parent && $0.role == nil }) else { throw EngineError.invalidTarget }
            remoteParent = try await store.remoteID(of: parent, account: account)
        }
        let name = try Self.checked(name, among: mailboxes.filter { $0.parentID == parent })
        let remote = try await call { [backend, remoteParent] in try await backend.createMailbox(named: name, in: remoteParent) }
        try await refreshMailboxes()
        guard let id = try await store.mailboxMap(of: account)[remote] else { throw StoreError.mailboxNotFound }
        return id
    }

    /// Changes the name; the local id stays, and so does everything nested.
    public func renameMailbox(_ id: MailboxID, to name: String) async throws {
        let mailboxes = try await editableMailboxes()
        guard let mailbox = mailboxes.first(where: { $0.id == id && $0.role == nil }) else { throw EngineError.invalidTarget }
        let name = try Self.checked(name, among: mailboxes.filter { $0.parentID == mailbox.parentID && $0.id != id })
        guard name != mailbox.name else { return }
        // Actions address messages by ids that may be about to change.
        try await sendPendingActions()
        guard let remote = try await store.remoteID(of: id, account: account) else { throw EngineError.invalidTarget }
        let changed = try await call { [backend] in try await backend.renameMailbox(remote, named: name) }
        stateEpoch += 1
        if !changed.isEmpty { try await store.mailboxesRenamed(changed, account: account) }
        try await refreshMailboxes()
        guard !changed.isEmpty else { return }
        // Until this is done the messages in the folders have ids the server does not know.
        let map = try await store.mailboxMap(of: account)
        for mailbox in changed.values.compactMap({ map[$0] }) { try await syncScope(.mailbox(mailbox)) }
    }

    /// Deletes a folder or a label with the nested ones. What happens to the messages: see
    /// `capabilities.keepsMailOfDeletedMailbox`.
    public func deleteMailbox(_ id: MailboxID) async throws {
        guard try await editableMailboxes().contains(where: { $0.id == id && $0.role == nil }) else { throw EngineError.invalidTarget }
        // What the user has moved out of it must be out before it is deleted.
        try await sendPendingActions()
        guard let remote = try await store.remoteID(of: id, account: account) else { return }
        try await call { [backend] in try await backend.deleteMailbox(remote) }
        stateEpoch += 1
        try await refreshMailboxes()
        if isRunning { background { try await $0.refresh() } }
    }

    private func editableMailboxes() async throws -> [MailboxItem] {
        guard capabilities.managesMailboxes else { throw EngineError.mailboxesNotSupported }
        return try await store.mailboxes(of: account).fetch()
    }

    private static func checked(_ name: String, among siblings: [MailboxItem]) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw EngineError.invalidMailboxName("Enter a name.") }
        guard name.count <= 200, !name.contains(where: \.isNewline) else { throw EngineError.invalidMailboxName("This name is too long.") }
        if siblings.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            throw EngineError.invalidMailboxName("“\(name)” already exists.")
        }
        return name
    }
}
