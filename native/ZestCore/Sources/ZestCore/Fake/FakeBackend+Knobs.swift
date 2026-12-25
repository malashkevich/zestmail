import Foundation

// FakeBackend knobs for tests and the demo. None of them counts as a backend call: counters, latency and
// injected failures apply only to MailBackend methods.

/// When `events()` reports changes.
public enum FakeEventPolicy: Sendable {
    /// Never: the engine learns about changes only if it asks.
    case never
    /// Only about what the "outside world" did. The default.
    case externalOnly
    /// Also about its own `apply`, `send` and `saveDraft`.
    case all
}

/// When an injected failure fires.
public enum FakeFailurePhase: Sendable {
    /// The request never arrived: the state is unchanged.
    case beforeEffect
    /// The server did everything but the response was lost: the state has changed, the call throws.
    case afterEffect
}

extension FakeBackend {
    // MARK: - Latency, failures, counters

    /// Artificial latency before every response. Cancelling the task during it throws CancellationError.
    public func setDelay(_ delay: Duration) { self.delay = delay }

    /// The next `count` calls of the operation will fail. Several calls of this knob queue up.
    public func injectFailure(_ error: BackendError, for operation: FakeOperation, count: Int = 1,
                              phase: FakeFailurePhase = .beforeEffect) {
        let failure = PlannedFailure(error: error, phase: phase)
        failures[operation, default: []] += Array(repeating: failure, count: max(count, 0))
    }

    /// The operations fail with this error until it is removed (`nil` or `clearFailures()`). No list of
    /// operations means all of them: "no network", "token revoked". The `injectFailure` queue fires first.
    public func setPersistentFailure(_ error: BackendError?,
                                     for operations: Set<FakeOperation> = Set(FakeOperation.allCases)) {
        for operation in operations { persistentFailures[operation] = error }
    }

    /// Remove all injected failures.
    public func clearFailures() {
        failures = [:]
        persistentFailures = [:]
    }

    /// How many times the operation was called (including failed calls).
    public func callCount(_ operation: FakeOperation) -> Int { calls[operation, default: 0] }

    public func resetCallCounts() { calls = [:] }

    /// Actions that `apply` really performed, in order (including repeats and those whose response was "lost").
    public func appliedMutations() -> [Mutation] { mutations }

    /// Page size of `search` (25 by default).
    public func setSearchPageSize(_ size: Int) { searchPageSize = max(size, 1) }

    /// false: headers come without `RemoteHeader.list`, as before the app asked for it.
    public func setHeadersHaveLists(_ have: Bool) { headersHaveLists = have }

    /// false: a plain SMTP server that accepts messages and keeps no copy; `findSent` finds nothing until
    /// `saveSentCopy`.
    public func setSavesSentCopies(_ saves: Bool) { savesSentCopies = saves }

    /// Everything `send` accepted, in order, including the messages whose response was lost.
    public func acceptedMessages() -> [Data] { accepted }

    public func setEventPolicy(_ policy: FakeEventPolicy) { eventPolicy = policy }

    /// How many `events()` streams are alive now.
    public nonisolated var eventListenerCount: Int { hub.count }

    // MARK: - "Server" state for checks

    /// Container id by role or by the path of a custom container.
    public func mailboxID(for role: MailboxRole) -> RemoteMailboxID? {
        mailboxes.first { $0.role == role }?.id
    }

    public func mailboxID(forPath path: String) -> RemoteMailboxID? { userMailboxIDs[path] }

    /// The same as `listMailboxes` would return.
    public func currentMailboxes() -> [RemoteMailbox] { mailboxesWithCounts() }

    /// All headers of the container, newest first. Empty for an unknown container.
    public func headers(in mailbox: RemoteMailboxID) -> [RemoteHeader] {
        // Only an invalid token can throw, and there is none here.
        (try? headerPage(before: nil, limit: .max) { $0.mailboxes.contains(mailbox) })?.headers ?? []
    }

    /// The full state: headers by container, including empty ones.
    public func headersByMailbox() -> [RemoteMailboxID: [RemoteHeader]] {
        Dictionary(uniqueKeysWithValues: mailboxes.map { ($0.id, headers(in: $0.id)) })
    }

    public func header(for id: RemoteMessageID) -> RemoteHeader? { makeHeader(id) }

    /// All messages with this Message-ID: this is how a message is found after a move in folder mode.
    public func messageIDs(rfcMessageID: String) -> [RemoteMessageID] {
        records.filter { $0.value.rfcMessageID == rfcMessageID }.map(\.key).sorted { $0.rawValue < $1.rawValue }
    }

    /// All messages with their containers.
    public func allMemberships() -> [RemoteMessageID: Set<RemoteMailboxID>] {
        records.mapValues(\.mailboxes)
    }

    // MARK: - Outside world: messages

    /// A new message arrived.
    /// - Parameters:
    ///   - date: nil means a minute newer than the newest message in the mailbox, so the message comes first.
    ///   - rfcMessageID: nil means unique. Two messages can share one: a message to oneself, a copy in another
    ///     folder.
    ///   - parent: the message this one replies to: fills in References and the thread.
    ///   - mailbox: nil means Inbox.
    ///   - recipients: the addresses in To. nil means only the owner.
    @discardableResult
    public func deliver(from: EmailAddress = EmailAddress(name: "New Sender", email: "new@outside.example"),
                        subject: String, text: String = "Hello", html: String? = nil,
                        attachments: [FakeAttachment] = [], date: Date? = nil,
                        isRead: Bool = false, isFlagged: Bool = false,
                        rfcMessageID: String? = nil, replyingTo parent: RemoteMessageID? = nil,
                        to mailbox: RemoteMailboxID? = nil, recipients: [EmailAddress]? = nil, cc: [EmailAddress] = [],
                        headerLines: [String] = []) throws -> RemoteMessageID {
        guard let target = mailbox ?? mailboxID(for: .inbox), mailboxes.contains(where: { $0.id == target }) else {
            throw BackendError.notFound
        }
        let newest = records.values.map(\.message.date).max() ?? Date()
        let message = FakeMessage(key: takeKey(), from: from, to: recipients ?? [owner], cc: cc, subject: subject, text: text, html: html,
                                  attachments: attachments, date: date ?? newest.addingTimeInterval(60),
                                  isRead: isRead, isFlagged: isFlagged, headerLines: headerLines)
        var record = Record(message: message, mailboxes: [target], rfcMessageID: rfcMessageID)
        if let parent {
            guard let original = records[parent] else { throw BackendError.notFound }
            record.references = original.references + [original.rfcMessageID]
        }
        if capabilities.serverThreads {
            record.threadID = thread(forReferences: record.references) ?? Self.threadID(message.key)
        }
        let start = sequence
        let id = insert(record)
        notify(since: start, external: true)
        return id
    }

    /// Another client performed an action. Same semantics as `apply`, but without counters, latency and
    /// failures.
    public func remoteApply(_ mutation: Mutation) throws {
        let start = sequence
        try execute(mutation)
        notify(since: start, external: true)
    }

    /// Another client marked the message read or unread.
    public func remoteSetRead(_ id: RemoteMessageID, _ isRead: Bool) throws {
        try requireMessage(id)
        try remoteApply(.setRead([id], isRead))
    }

    public func remoteSetFlagged(_ id: RemoteMessageID, _ isFlagged: Bool) throws {
        try requireMessage(id)
        try remoteApply(.setFlagged([id], isFlagged))
    }

    /// Another client moved the message. Returns its id after the move: in folder mode it is new.
    @discardableResult
    public func remoteMove(_ id: RemoteMessageID, to mailbox: RemoteMailboxID) throws -> RemoteMessageID {
        try requireMessage(id)
        guard mailboxes.contains(where: { $0.id == mailbox }) else { throw BackendError.notFound }
        let start = sequence
        let moved = place(id, in: mailbox) ?? id
        notify(since: start, external: true)
        return moved
    }

    /// The message is deleted for good, bypassing Trash.
    public func remoteDelete(_ id: RemoteMessageID) throws {
        try requireMessage(id)
        let start = sequence
        delete(id)
        notify(since: start, external: true)
    }

    private func requireMessage(_ id: RemoteMessageID) throws {
        guard records[id] != nil else { throw BackendError.notFound }
    }

    // MARK: - Outside world: containers

    // The contract has no separate "container list changed" event. An ordinary `.changed` arrives: `.account`
    // in label mode, `.mailbox(id)` of the added, deleted or renamed folder in folder mode.

    /// A new custom container, the path uses "/". The parent must exist.
    @discardableResult
    public func addMailbox(path: String) throws -> RemoteMailboxID { try addMailbox(path: path, external: true) }

    func addMailbox(path: String, external: Bool) throws -> RemoteMailboxID {
        guard let name = path.split(separator: "/").last, userMailboxIDs[path] == nil else {
            throw Self.badRequest("Mailbox name is empty or already taken")
        }
        let parentPath = Self.parentPath(path)
        let parent = parentPath.flatMap { userMailboxIDs[$0] }
        if parentPath != nil, parent == nil { throw BackendError.notFound }
        let id = makeMailboxID(path: path)
        guard !mailboxes.contains(where: { $0.id == id }) else {
            throw Self.badRequest("Mailbox name is empty or already taken")
        }
        userMailboxIDs[path] = id
        mailboxes.append(RemoteMailbox(id: id, name: String(name), kind: mode, parentID: parent))
        notify(folders: [id], external: external)
        return id
    }

    /// Delete a custom container together with the nested ones. Labels: messages stay and lose the label.
    /// Folders: messages are deleted with the folder.
    public func removeMailbox(_ id: RemoteMailboxID) throws { try removeMailbox(id, external: true) }

    func removeMailbox(_ id: RemoteMailboxID, external: Bool) throws {
        let doomed = Set(try subtree(of: id).map(\.id))
        for (messageID, record) in records where !record.mailboxes.isDisjoint(with: doomed) {
            switch mode {
            case .labels: update(messageID) { $0.mailboxes.subtract(doomed) }
            case .folders: delete(messageID)
            }
        }
        mailboxes.removeAll { doomed.contains($0.id) }
        userMailboxIDs = userMailboxIDs.filter { !doomed.contains($0.value) }
        notify(folders: doomed, external: external)
    }

    /// Rename a custom container (the last part of the path). Returns the id after renaming. Labels: the id
    /// stays the same. Folders: the id is the path, so the folder, nested folders and all messages in them get
    /// new ids, and the old folders disappear.
    @discardableResult
    public func renameMailbox(_ id: RemoteMailboxID, to name: String) throws -> RemoteMailboxID {
        try renameMailbox(id, to: name, external: true)[id] ?? id
    }

    func renameMailbox(_ id: RemoteMailboxID, to name: String, external: Bool) throws -> [RemoteMailboxID: RemoteMailboxID] {
        let affected = try subtree(of: id)
        guard let oldPath = affected.first?.path else { throw BackendError.notFound }
        let newPath = (Self.parentPath(oldPath).map { $0 + "/" } ?? "") + name
        guard newPath != oldPath else { return [:] }
        guard !name.isEmpty, !name.contains("/"), userMailboxIDs[newPath] == nil,
              mode == .labels || !mailboxes.contains(where: { $0.id.rawValue == newPath })
        else { throw Self.badRequest("Mailbox name is empty or already taken") }

        var newIDs: [RemoteMailboxID: RemoteMailboxID] = [:]
        for (oldID, path) in affected {
            let path1 = newPath + path.dropFirst(oldPath.count)
            let newID = mode == .labels ? oldID : makeMailboxID(path: path1)
            userMailboxIDs[path] = nil
            userMailboxIDs[path1] = newID
            newIDs[oldID] = newID
        }
        for index in mailboxes.indices {
            if mailboxes[index].id == id { mailboxes[index].name = name }
            if let newID = newIDs[mailboxes[index].id] { mailboxes[index].id = newID }
            if let parent = mailboxes[index].parentID, let newID = newIDs[parent] { mailboxes[index].parentID = newID }
        }
        if mode == .folders {
            for messageID in records.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                if let folder = records[messageID]?.mailboxes.first, let newID = newIDs[folder] {
                    relocate(messageID, to: newID)
                }
            }
        }
        notify(folders: Set(newIDs.keys).union(newIDs.values), external: external)
        return newIDs
    }

    /// The container and all nested ones, parents first. System containers cannot be changed.
    func subtree(of id: RemoteMailboxID) throws -> [(id: RemoteMailboxID, path: String)] {
        guard let mailbox = mailboxes.first(where: { $0.id == id }) else { throw BackendError.notFound }
        guard mailbox.role == nil, let path = userMailboxIDs.first(where: { $0.value == id })?.key else {
            throw Self.badRequest("System mailboxes cannot be changed")
        }
        return userMailboxIDs.filter { $0.key == path || $0.key.hasPrefix(path + "/") }
            .sorted { $0.key < $1.key }.map { (id: $0.value, path: $0.key) }
    }

    private static func parentPath(_ path: String) -> String? {
        path.lastIndex(of: "/").map { String(path[..<$0]) }
    }

    private func makeMailboxID(path: String) -> RemoteMailboxID {
        guard mode == .folders else {
            defer { nextLabelNumber += 1 }
            return RemoteMailboxID("Label_\(nextLabelNumber)")
        }
        // A folder with this path may have existed before: its old cursors are no longer valid.
        let id = RemoteMailboxID(path)
        sequence += 1
        mailboxHistoryStart[id] = sequence
        return id
    }

    // MARK: - Outside world: history

    /// The server forgot the history: all cursors issued before this get `resetRequired`. Messages and their
    /// ids don't change.
    public func expireHistory() {
        sequence += 1
        historyStart = sequence
        log = []
    }

    /// Folder mode only: the folder's UIDVALIDITY changed. Its cursors are stale and all messages in it got new
    /// ids (Message-IDs are the same), while `changes` says nothing about it: the engine must reconcile the
    /// folder through `page`. Returns a map from old ids to new ones.
    @discardableResult
    public func renumberMailbox(_ id: RemoteMailboxID) throws -> [RemoteMessageID: RemoteMessageID] {
        guard mode == .folders else { throw Self.badRequest("Message ids are permanent in this mode") }
        guard mailboxes.contains(where: { $0.id == id }) else { throw BackendError.notFound }
        var mapping: [RemoteMessageID: RemoteMessageID] = [:]
        let members = records.filter { $0.value.mailboxes.contains(id) }
            .sorted { ($0.value.message.date, $0.key.rawValue) < ($1.value.message.date, $1.key.rawValue) }
        for (oldID, record) in members {
            let newID = makeID(for: record)
            records[oldID] = nil
            records[newID] = record
            mapping[oldID] = newID
        }
        sequence += 1
        mailboxHistoryStart[id] = sequence
        notify(folders: [id], external: true)
        return mapping
    }
}
