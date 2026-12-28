import Foundation

/// FakeBackend operations: failures are injected into them and calls are counted by them.
public enum FakeOperation: Hashable, Sendable, CaseIterable {
    case listMailboxes, changes, page, fetchRaw, apply, send, findSent, saveDraft, deleteDraft, search,
         fetchHeaders, saveSentCopy, thread, createMailbox, renameMailbox, deleteMailbox, fetchListHeaders
}

/// An in-memory mail backend. One set of messages is laid out in two modes: `.labels`, like Gmail (a message
/// can have several containers, there are virtual "Flagged" and "All Mail"), and `.folders`, like IMAP (each
/// message is in exactly one folder, the flag is only an attribute). The identifiers deliberately have a
/// different shape in the two modes: nothing above the backend may parse them.
///
/// This file implements the protocol. The knobs for tests (the "outside world", failures, reading the state)
/// are in FakeBackend+Knobs.swift.
///
/// Decisions where the contract leaves freedom:
/// - A message that appeared and disappeared after the cursor comes as a `removal`: the engine could have seen
///   it through `page` between getting the cursor and calling `changes`.
/// - Labels: "Flagged" and "All Mail" are computed. A message in Trash or Junk is not visible in them but keeps
///   `isFlagged`.
/// - Labels: a message in Trash is in no other container, but it is still a sent message or a draft, as in Gmail: out of
///   Trash it is in Sent or Drafts again.
/// - Labels: `move` out of Trash or Junk removes those too, otherwise the message would stay in Trash.
/// - `saveDraft` with a replacement returns a new `id` in both modes and the old one disappears (both Gmail and
///   IMAP behave this way).
/// - `send` leaves the message in Sent in both modes: in label mode the "server" does it (`keepsSentCopy ==
///   true`), in folder mode the backend itself. The engine never has to store a copy.
public actor FakeBackend: MailBackend {
    public nonisolated let capabilities: BackendCapabilities
    public nonisolated let mode: ContainerKind
    nonisolated let hub = FakeEventHub()
    let owner: EmailAddress

    // The "server" state. Not private only because of the knobs extension in the neighbouring file.
    var mailboxes: [RemoteMailbox] = []
    var records: [RemoteMessageID: Record] = [:]
    /// Paths of custom containers → id.
    var userMailboxIDs: [String: RemoteMailboxID] = [:]
    /// The next uid in the folder. Not reset even if the folder was deleted: ids are never reused.
    var nextUID: [RemoteMailboxID: Int]
    var nextKey: Int
    var nextLabelNumber: Int

    // The change log.
    /// Cursors of another instance (for example, from the database of a previous launch) are considered stale.
    let instance = UUID().uuidString
    var sequence = 0
    var log: [LogEntry] = []
    /// Cursors with a number below this are stale.
    var historyStart = 0
    /// The same for a single folder: it was created or recreated after the cursor.
    var mailboxHistoryStart: [RemoteMailboxID: Int] = [:]

    // Knobs.
    var delay: Duration
    var failures: [FakeOperation: [PlannedFailure]] = [:]
    var persistentFailures: [FakeOperation: BackendError] = [:]
    var calls: [FakeOperation: Int] = [:]
    var mutations: [Mutation] = []
    var eventPolicy: FakeEventPolicy = .externalOnly
    var searchPageSize = 25
    /// false: headers come without `list`, as from a version that did not ask; `fetchListHeaders` still answers.
    var headersHaveLists = true
    /// false: `send` accepts a message without a copy in Sent, so `findSent` never finds it.
    var savesSentCopies = true
    /// Everything `send` accepted, including the messages whose response was lost.
    var accepted: [Data] = []

    struct Record {
        /// `message.location` and `message.extraLabels` are only the initial layout; `mailboxes` knows where
        /// the message is now.
        var message: FakeMessage
        var mailboxes: Set<RemoteMailboxID>
        /// Labels: Sent or Drafts of a message that is in Trash now.
        var hidden: Set<RemoteMailboxID> = []
        var rfcMessageID: String
        var references: [String] = []
        var inReplyTo: String?
        var threadID: RemoteThreadID?
        /// The message arrived already built (send, saveDraft).
        var raw: Data?
        var hasAttachments: Bool
        /// Size of the raw message; computed on first access.
        var size: Int?

        init(message: FakeMessage, mailboxes: Set<RemoteMailboxID>, rfcMessageID: String? = nil) {
            self.message = message
            self.mailboxes = mailboxes
            self.rfcMessageID = rfcMessageID ?? message.rfcMessageID
            hasAttachments = !message.attachments.isEmpty
        }

        var data: Data { raw ?? FakeRFC822.build(message, messageID: rfcMessageID, references: references) }
    }

    /// "Something happened to the message." What exactly is seen from the current state, so changes collapse by
    /// themselves.
    struct LogEntry {
        var sequence: Int
        var id: RemoteMessageID
        /// The message's folder (folder mode).
        var folder: RemoteMailboxID?
    }

    struct PlannedFailure {
        var error: BackendError
        var phase: FakeFailurePhase
    }

    private struct CursorPayload: Codable {
        var instance: String
        /// The folder the cursor was issued for; nil means the whole account.
        var folder: String?
        var sequence: Int
    }

    /// Sort key: newest first, by id for equal dates.
    private struct SortKey: Comparable {
        var millis: Int64
        var id: String
        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            lhs.millis != rhs.millis ? lhs.millis > rhs.millis : lhs.id > rhs.id
        }
    }

    /// - Parameter deletesPermanently: false makes the backend refuse permanent deletion, as Gmail does.
    public init(mode: ContainerKind, dataset: FakeDataset = .sample(), delay: Duration = .zero,
                deletesPermanently: Bool = true) {
        self.mode = mode
        self.delay = delay
        owner = dataset.owner
        switch mode {
        case .labels:
            capabilities = BackendCapabilities(containerKind: .labels, serverThreads: true, syncScope: .account,
                                               keepsSentCopy: true, customLabels: true, deletesPermanently: deletesPermanently,
                                               searchesFilenames: true, managesMailboxes: true, listHeaderBatch: 25,
                                               prefetchConcurrency: 3)
        case .folders:
            capabilities = BackendCapabilities(containerKind: .folders, serverThreads: false, syncScope: .mailbox,
                                               keepsSentCopy: false, customLabels: false,
                                               deletesPermanently: deletesPermanently, managesMailboxes: true, listHeaderBatch: 25)
        }
        let layout = Self.layout(mode: mode, dataset: dataset)
        mailboxes = layout.mailboxes
        records = layout.records
        userMailboxIDs = layout.userIDs
        nextUID = layout.nextUID
        nextKey = (dataset.messages.map(\.key).max() ?? 0) + 1
        nextLabelNumber = dataset.userMailboxes.count + 1
    }

    // MARK: - MailBackend: reading

    public func listMailboxes() async throws -> [RemoteMailbox] {
        try await perform(.listMailboxes) { mailboxesWithCounts() }
    }

    public func changes(in scope: SyncScope, since cursor: SyncCursor?, limit: Int) async throws -> ChangeBatch {
        try await perform(.changes) {
            let folder = try folder(of: scope)
            guard let cursor else { return ChangeBatch(nextCursor: encodeCursor(sequence, folder: folder)) }
            let payload = try decodeCursor(cursor, folder: folder)
            let start = max(historyStart, folder.flatMap { mailboxHistoryStart[$0] } ?? 0)
            guard payload.instance == instance, payload.sequence >= start else {
                // Return the same stale cursor: if the engine saves it by mistake, it gets a reset again
                // instead of silently missing changes.
                return ChangeBatch(nextCursor: cursor, resetRequired: true)
            }
            guard payload.sequence <= sequence else { throw Self.badRequest("Invalid cursor") }

            // limit counts distinct messages: repeated changes of one message take no extra room.
            var ids: [RemoteMessageID] = []
            var seen = Set<RemoteMessageID>()
            var next = sequence
            var hasMore = false
            var consumed = payload.sequence
            for entry in log where entry.sequence > payload.sequence && entry.folder == folder {
                if !seen.contains(entry.id) {
                    if ids.count == max(limit, 1) {
                        next = consumed
                        hasMore = true
                        break
                    }
                    seen.insert(entry.id)
                    ids.append(entry.id)
                }
                consumed = entry.sequence
            }
            var batch = ChangeBatch(nextCursor: encodeCursor(next, folder: folder), hasMore: hasMore)
            for id in ids {
                if let header = makeHeader(id) { batch.upserts.append(header) } else { batch.removals.append(id) }
            }
            return batch
        }
    }

    public func page(of mailbox: RemoteMailboxID, before token: PageToken?, limit: Int) async throws -> HeaderPage {
        try await perform(.page) {
            guard mailboxes.contains(where: { $0.id == mailbox }) else { throw BackendError.notFound }
            return try headerPage(before: token, limit: limit) { $0.mailboxes.contains(mailbox) }
        }
    }

    public func fetchRaw(_ id: RemoteMessageID) async throws -> Data {
        try await perform(.fetchRaw) {
            guard let record = records[id] else { throw BackendError.notFound }
            return record.data
        }
    }

    public func messages(inThread thread: RemoteThreadID) async throws -> [RemoteMessageID] {
        try await perform(.thread) {
            guard capabilities.serverThreads else { return [] }
            let found = records.filter { $0.value.threadID == thread }.map(\.key)
            guard !found.isEmpty else { throw BackendError.notFound }
            return found
        }
    }

    /// Each word is a substring of the subject, participants or text, case-insensitive. Quotes mean nothing. An
    /// empty text matches every message. Addresses are matched approximately, as servers do.
    public func search(_ query: RemoteQuery, page: PageToken?) async throws -> SearchPage {
        try await perform(.search) {
            let places = query.places
            guard places.allSatisfy({ place in mailboxes.contains { $0.id == place } }) else { throw BackendError.notFound }
            let words = query.text.split { $0.isWhitespace || "\"“”«»".contains($0) }
            let hidden = Set(mailboxes.filter { $0.role == .trash || $0.role == .junk }.map(\.id))
            let found = try headerPage(before: page, limit: searchPageSize) { record in
                guard record.mailboxes.isSuperset(of: places), record.mailboxes.isDisjoint(with: query.excludedMailboxes),
                      !places.isEmpty || record.mailboxes.isDisjoint(with: hidden) else { return false }
                let message = record.message
                guard query.conditions.allSatisfy({ satisfies($0, message) }) else { return false }
                if let person = query.participant {
                    let people = switch person.role {
                    case .with: [message.from] + message.to + message.cc
                    case .from: [message.from]
                    case .to: message.to
                    case .cc: message.cc
                    }
                    guard people.contains(where: { $0.email.range(of: person.email, options: .caseInsensitive) != nil })
                    else { return false }
                }
                let people = ([message.from] + message.to + message.cc).flatMap { [$0.name ?? "", $0.email] }
                let content = ([message.subject, message.text] + people).joined(separator: "\n")
                return words.allSatisfy { content.range(of: $0, options: .caseInsensitive) != nil }
            }
            return SearchPage(ids: found.headers.map(\.id), nextToken: found.nextToken)
        }
    }

    /// Substrings, as servers match. Dates are coarse in "folders" mode, as in IMAP: whole days with one to spare.
    private func satisfies(_ condition: SearchCondition, _ message: FakeMessage) -> Bool {
        func contains(_ text: String, _ part: String) -> Bool { text.range(of: part, options: .caseInsensitive) != nil }
        let holds: Bool
        switch condition.test {
        case let .person(names, role):
            let people = switch role {
            case .with: [message.from] + message.to + message.cc
            case .from: [message.from]
            case .to: message.to
            case .cc: message.cc
            }
            holds = names.contains { name in people.contains { contains($0.name ?? "", name) || contains($0.email, name) } }
        case .subject(let text): holds = contains(message.subject, text)
        case .text(let text): holds = contains(message.subject, text) || contains(message.text, text)
        case .filename(let text):
            guard capabilities.searchesFilenames else { return true }
            holds = message.attachments.contains { contains($0.filename, text) }
        case .hasAttachment: holds = !message.attachments.isEmpty
        // The engine keeps these to itself.
        case .local: return true
        case .isUnread: holds = !message.isRead
        case .isFlagged: holds = message.isFlagged
        case let .date(from, until):
            guard mode == .folders else {
                holds = from.map { message.date >= $0 } != false && until.map { message.date < $0 } != false
                break
            }
            let slack: TimeInterval = 86400
            if condition.isNegated {
                return from.map { message.date < $0 + slack } == true || until.map { message.date >= $0 - slack } == true
            }
            holds = from.map { message.date >= $0 - slack } != false && until.map { message.date < $0 + slack } != false
        }
        return holds != condition.isNegated
    }

    public func fetchHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteHeader] {
        try await perform(.fetchHeaders) { ids.compactMap(makeHeader) }
    }

    public func fetchListHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteMessageID: ListHeaders] {
        try await perform(.fetchListHeaders) {
            Dictionary(ids.compactMap { id in records[id].map { (id, Self.listHeaders($0)) } }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// From the lines on top of the raw message.
    private static func listHeaders(_ record: Record) -> ListHeaders {
        ListHeaders { name in
            record.message.headerLines.filter { $0.lowercased().hasPrefix(name.lowercased() + ":") }.map { String($0.dropFirst(name.count + 1)) }
        }
    }

    public nonisolated func events() -> AsyncStream<BackendEvent> { hub.subscribe() }

    // MARK: - MailBackend: writing

    public func apply(_ mutation: Mutation) async throws {
        try await perform(.apply) {
            let start = sequence
            try execute(mutation)
            mutations.append(mutation)
            notify(since: start, external: false)
        }
    }

    public func send(_ rfc822: Data, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        try await perform(.send) {
            let start = sequence
            if mode == .labels, let thread, !records.values.contains(where: { $0.threadID == thread }) {
                throw BackendError.notFound
            }
            accepted.append(rfc822)
            guard savesSentCopies else { return RemoteMessageID("sent:\(accepted.count)") }
            let id = try insertRaw(rfc822, role: .sent, thread: thread)
            notify(since: start, external: false)
            return id
        }
    }

    public func saveSentCopy(_ rfc822: Data) async throws {
        try await perform(.saveSentCopy) {
            let start = sequence
            let sent = try requireMailbox(.sent), messageID = FakeRFC822.parse(rfc822)?.messageID
            guard !records.values.contains(where: { $0.rfcMessageID == messageID && $0.mailboxes.contains(sent) }) else { return }
            _ = try insertRaw(rfc822, role: .sent, thread: nil)
            notify(since: start, external: false)
        }
    }

    public func findSent(rfcMessageID: String) async throws -> RemoteMessageID? {
        try await perform(.findSent) {
            let sent = try requireMailbox(.sent)
            return records.first { $0.value.rfcMessageID == rfcMessageID && $0.value.mailboxes.contains(sent) }?.key
        }
    }

    public func deleteDraft(_ id: RemoteMessageID) async throws {
        try await perform(.deleteDraft) {
            let start = sequence
            guard let old = records[id] else { return }
            guard old.mailboxes.contains(try requireMailbox(.drafts)) else { throw Self.badRequest("Message is not a draft") }
            delete(id)
            notify(since: start, external: false)
        }
    }

    public func saveDraft(_ rfc822: Data, replacing: RemoteMessageID?,
                          replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        try await perform(.saveDraft) {
            let start = sequence
            let old = replacing.flatMap { records[$0] }
            if let old, let drafts = mailboxID(for: .drafts), !old.mailboxes.contains(drafts) {
                throw Self.badRequest("Message is not a draft")
            }
            // First the new one, then deletion of the old one: on a parsing error the old draft stays.
            let id = try insertRaw(rfc822, role: .drafts, thread: old?.threadID ?? thread ?? threadByReferences(in: rfc822))
            if let replacing { delete(replacing) }
            notify(since: start, external: false)
            return id
        }
    }

    // MARK: - MailBackend: containers

    public func createMailbox(named name: String, in parent: RemoteMailboxID?) async throws -> RemoteMailboxID {
        try await perform(.createMailbox) {
            guard !name.contains("/") else { throw Self.badRequest("The name can’t contain “/”.") }
            let prefix = try parent.map { try subtree(of: $0)[0].path + "/" } ?? ""
            return try addMailbox(path: prefix + name, external: false)
        }
    }

    @discardableResult
    public func renameMailbox(_ id: RemoteMailboxID, named name: String) async throws -> [RemoteMailboxID: RemoteMailboxID] {
        try await perform(.renameMailbox) { try renameMailbox(id, to: name, external: false).filter { $0 != $1 } }
    }

    public func deleteMailbox(_ id: RemoteMailboxID) async throws {
        try await perform(.deleteMailbox) {
            guard mailboxes.contains(where: { $0.id == id }) else { return }
            try removeMailbox(id, external: false)
        }
    }

    // MARK: - Common call wrapper

    /// Counter, latency, cancellation and the scheduled failure around every operation. `body` is synchronous:
    /// the state changes atomically, with no other calls in between.
    private func perform<T>(_ operation: FakeOperation, _ body: () throws -> T) async throws -> T {
        calls[operation, default: 0] += 1
        if delay > .zero { try await Task.sleep(for: delay) }
        try Task.checkCancellation()
        var planned = persistentFailures[operation].map { PlannedFailure(error: $0, phase: .beforeEffect) }
        if var queue = failures[operation], !queue.isEmpty {
            planned = queue.removeFirst()
            failures[operation] = queue
        }
        if let planned, planned.phase == .beforeEffect { throw planned.error }
        let result = try body()
        if let planned { throw planned.error }
        return result
    }

    static func badRequest(_ message: String) -> BackendError { .server(status: 400, message: message) }

    // MARK: - Change log and events

    private func record(_ id: RemoteMessageID, folder: RemoteMailboxID?) {
        sequence += 1
        log.append(LogEntry(sequence: sequence, id: id, folder: mode == .folders ? folder : nil))
    }

    /// Tell subscribers about the scopes touched after `start`.
    func notify(since start: Int, external: Bool) {
        let touched = log.reversed().prefix { $0.sequence > start }
        guard !touched.isEmpty else { return }
        notify(folders: Set(touched.compactMap(\.folder)), external: external)
    }

    /// Label mode: one event for the account. Folder mode: one event per folder.
    func notify(folders: Set<RemoteMailboxID>, external: Bool) {
        guard eventPolicy == .all || (eventPolicy == .externalOnly && external) else { return }
        switch mode {
        case .labels: hub.emit(.changed(.account))
        case .folders:
            for folder in folders.sorted(by: { $0.rawValue < $1.rawValue }) { hub.emit(.changed(.mailbox(folder))) }
        }
    }

    /// Checks that the kind of scope fits the mode. nil means the whole account.
    private func folder(of scope: SyncScope) throws -> RemoteMailboxID? {
        switch (scope, mode) {
        case (.account, .labels): return nil
        case let (.mailbox(id), .folders):
            guard mailboxes.contains(where: { $0.id == id }) else { throw BackendError.notFound }
            return id
        case (.account, .folders): throw Self.badRequest("This backend syncs per mailbox, not per account")
        case (.mailbox, .labels): throw Self.badRequest("This backend syncs per account, not per mailbox")
        }
    }

    private func encodeCursor(_ sequence: Int, folder: RemoteMailboxID?) -> SyncCursor {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = CursorPayload(instance: instance, folder: folder?.rawValue, sequence: sequence)
        // Encoding a structure of strings and a number cannot fail.
        return SyncCursor(rawValue: (try? encoder.encode(payload)) ?? Data())
    }

    private func decodeCursor(_ cursor: SyncCursor, folder: RemoteMailboxID?) throws -> CursorPayload {
        guard let payload = try? JSONDecoder().decode(CursorPayload.self, from: cursor.rawValue),
              payload.folder == folder?.rawValue, payload.sequence >= 0
        else { throw Self.badRequest("Invalid cursor") }
        return payload
    }

    // MARK: - Changing the state

    /// An action with the contract's semantics. Shared by `apply` and "another client".
    func execute(_ mutation: Mutation) throws {
        switch mutation {
        case let .setRead(ids, value):
            for id in ids { update(id) { $0.message.isRead = value } }
        case let .setFlagged(ids, value):
            for id in ids { update(id) { $0.message.isFlagged = value } }
        case let .archive(ids):
            switch mode {
            case .labels:
                let inbox = try requireMailbox(.inbox)
                for id in ids { update(id) { $0.mailboxes.remove(inbox) } }
            case .folders:
                let archive = try requireMailbox(.archive)
                for id in ids { relocate(id, to: archive) }
            }
        case let .trash(ids):
            let trash = try requireMailbox(.trash)
            for id in ids { place(id, in: trash) }
        case let .move(ids, target):
            guard let mailbox = mailboxes.first(where: { $0.id == target }) else { throw BackendError.notFound }
            if mode == .labels, mailbox.role == .sent || mailbox.role == .drafts {
                throw Self.badRequest("Cannot move messages to \(mailbox.name)")
            }
            for id in ids { place(id, in: target) }
        case let .addToMailbox(ids, target):
            let role = try editableLabel(target)
            for id in ids {
                switch role {
                case .inbox, .junk, .trash: place(id, in: target)
                case .flagged: update(id) { $0.message.isFlagged = true }
                default: update(id) { $0.mailboxes.insert(target) }
                }
            }
        case let .removeFromMailbox(ids, target):
            let role = try editableLabel(target)
            for id in ids {
                update(id) {
                    if role == .flagged { $0.message.isFlagged = false } else { $0.mailboxes.remove(target) }
                }
            }
        case let .relabel(ids, added, removed):
            for target in added + removed { _ = try editableLabel(target) }
            for id in ids {
                update(id) { record in
                    record.mailboxes.subtract(removed)
                    record.mailboxes.formUnion(added)
                }
            }
        case let .deletePermanently(ids):
            guard capabilities.deletesPermanently else {
                throw Self.badRequest("This backend doesn't delete messages permanently")
            }
            for id in ids { delete(id) }
        }
    }

    /// The label can be added and removed by hand. Returns its role.
    private func editableLabel(_ id: RemoteMailboxID) throws -> MailboxRole? {
        guard capabilities.customLabels else { throw Self.badRequest("Labels are not supported by this backend") }
        guard let mailbox = mailboxes.first(where: { $0.id == id }) else { throw BackendError.notFound }
        if let role = mailbox.role, [.sent, .drafts, .all].contains(role) {
            throw Self.badRequest("\(mailbox.name) cannot be added or removed")
        }
        return mailbox.role
    }

    private func requireMailbox(_ role: MailboxRole) throws -> RemoteMailboxID {
        guard let id = mailboxID(for: role) else { throw BackendError.notFound }
        return id
    }

    /// Move a message to a container: folders relocate it with a new id, labels are rearranged.
    @discardableResult
    func place(_ id: RemoteMessageID, in target: RemoteMailboxID) -> RemoteMessageID? {
        guard mode == .labels else { return relocate(id, to: target) }
        let role = mailboxes.first { $0.id == target }?.role
        let leaving = Set([MailboxRole.inbox, .junk, .trash].compactMap(mailboxID(for:)))
        update(id) { record in
            if role == .trash {
                record.hidden = record.mailboxes.intersection([MailboxRole.sent, .drafts].compactMap(mailboxID(for:)))
                record.mailboxes = []
            }
            if role == .flagged { record.message.isFlagged = true }
            record.mailboxes.subtract(leaving)
            record.mailboxes.insert(target)
        }
        return records[id] == nil ? nil : id
    }

    /// Change a message. Only a real change gets into the log, so repeating an action produces nothing.
    func update(_ id: RemoteMessageID, _ change: (inout Record) -> Void) {
        guard let old = records[id] else { return }
        var new = old
        change(&new)
        normalize(&new)
        guard new.mailboxes != old.mailboxes || new.message != old.message else { return }
        records[id] = new
        record(id, folder: new.mailboxes.first)
    }

    /// Label mode: "Flagged" and "All Mail" are computed from the rest of the state.
    private func normalize(_ record: inout Record) {
        guard mode == .labels else { return }
        if !record.hidden.isEmpty, let trash = mailboxID(for: .trash), !record.mailboxes.contains(trash) {
            record.mailboxes.formUnion(record.hidden)
            record.hidden = []
        }
        let hidden = [MailboxRole.trash, .junk].compactMap(mailboxID(for:)).contains(where: record.mailboxes.contains)
        func set(_ role: MailboxRole, _ present: Bool) {
            guard let id = mailboxID(for: role) else { return }
            if present { record.mailboxes.insert(id) } else { record.mailboxes.remove(id) }
        }
        set(.all, !hidden)
        set(.flagged, !hidden && record.message.isFlagged)
    }

    /// Folder mode: the message disappears from the old folder and appears in the new one with a new id.
    @discardableResult
    func relocate(_ id: RemoteMessageID, to folder: RemoteMailboxID) -> RemoteMessageID? {
        guard var record = records[id] else { return nil }
        guard !record.mailboxes.contains(folder) else { return id }
        delete(id)
        record.mailboxes = [folder]
        return insert(record)
    }

    /// Add a message and give it an id. In folder mode `record.mailboxes` contains exactly one folder.
    func insert(_ record: Record) -> RemoteMessageID {
        var record = record
        normalize(&record)
        let id = makeID(for: record)
        records[id] = record
        self.record(id, folder: record.mailboxes.first)
        return id
    }

    func delete(_ id: RemoteMessageID) {
        guard let old = records.removeValue(forKey: id) else { return }
        record(id, folder: old.mailboxes.first)
    }

    func makeID(for record: Record) -> RemoteMessageID {
        guard mode == .folders, let folder = record.mailboxes.first else { return Self.labelMessageID(record.message.key) }
        let uid = nextUID[folder, default: 1]
        nextUID[folder] = uid + 1
        return RemoteMessageID("\(folder.rawValue);\(uid)")
    }

    func takeKey() -> Int {
        defer { nextKey += 1 }
        return nextKey
    }

    private func insertRaw(_ data: Data, role: MailboxRole, thread: RemoteThreadID?) throws -> RemoteMessageID {
        guard let parsed = FakeRFC822.parse(data) else { throw Self.badRequest("Invalid RFC 822 message") }
        let mailbox = try requireMailbox(role)
        let message = FakeMessage(
            key: takeKey(), from: parsed.from.first ?? owner, to: parsed.to, cc: parsed.cc, subject: parsed.subject,
            text: parsed.text ?? parsed.html?.replacing(#/<[^>]*>/#, with: " ") ?? "", html: parsed.html,
            date: parsed.date ?? Date(), isRead: true, location: .role(role))
        var record = Record(message: message, mailboxes: [mailbox], rfcMessageID: parsed.messageID)
        // Like a real server, add a Message-ID if there was none.
        record.raw = parsed.messageID == nil ? Data("Message-ID: <\(record.rfcMessageID)>\r\n".utf8) + data : data
        record.references = parsed.references
        record.inReplyTo = parsed.inReplyTo
        record.hasAttachments = parsed.hasAttachments
        if capabilities.serverThreads { record.threadID = thread ?? Self.threadID(message.key) }
        return insert(record)
    }

    /// The thread of the message that `References` point to (for a reply draft without an explicit thread).
    private func threadByReferences(in data: Data) -> RemoteThreadID? {
        FakeRFC822.parse(data).flatMap { thread(forReferences: $0.references) }
    }

    func thread(forReferences references: [String]) -> RemoteThreadID? {
        for reference in references.reversed() {
            if let match = records.values.first(where: { $0.rfcMessageID == reference }) { return match.threadID }
        }
        return nil
    }

    // MARK: - Reading the state

    /// Containers with counters computed from the messages.
    func mailboxesWithCounts() -> [RemoteMailbox] {
        var total: [RemoteMailboxID: Int] = [:], unread: [RemoteMailboxID: Int] = [:]
        for record in records.values {
            for id in record.mailboxes {
                total[id, default: 0] += 1
                if !record.message.isRead { unread[id, default: 0] += 1 }
            }
        }
        return mailboxes.map { mailbox in
            var mailbox = mailbox
            mailbox.totalCount = total[mailbox.id, default: 0]
            mailbox.unreadCount = unread[mailbox.id, default: 0]
            return mailbox
        }
    }

    func makeHeader(_ id: RemoteMessageID) -> RemoteHeader? {
        guard let record = records[id] else { return nil }
        let message = record.message
        let size = record.size ?? record.data.count
        records[id]?.size = size
        return RemoteHeader(
            id: id, threadID: record.threadID,
            mailboxes: record.mailboxes.sorted { $0.rawValue < $1.rawValue },
            rfcMessageID: record.rfcMessageID, inReplyTo: record.inReplyTo ?? record.references.last,
            references: record.references,
            from: [message.from], to: message.to, cc: message.cc,
            subject: message.subject, preview: message.preview, date: message.date, size: size,
            isRead: message.isRead, isFlagged: message.isFlagged, isAnswered: false,
            isDraft: mailboxID(for: .drafts).map(record.mailboxes.contains) ?? false,
            hasAttachments: record.hasAttachments, list: headersHaveLists ? Self.listHeaders(record) : nil)
    }

    /// A page of messages matching the condition, newest first.
    func headerPage(before token: PageToken?, limit: Int, where matches: (Record) -> Bool) throws -> HeaderPage {
        let after = try token.map(Self.decode)
        let remaining = records
            .filter { matches($0.value) }
            .map { (key: Self.sortKey(id: $0.key, date: $0.value.message.date), id: $0.key) }
            .filter { entry in after.map { $0 < entry.key } ?? true }
            .sorted { $0.key < $1.key }
        let slice = remaining.prefix(max(limit, 1))
        let next = remaining.count > slice.count ? slice.last.map { Self.encode($0.key) } : nil
        return HeaderPage(headers: slice.compactMap { makeHeader($0.id) }, nextToken: next)
    }

    private static func sortKey(id: RemoteMessageID, date: Date) -> SortKey {
        SortKey(millis: Int64((date.timeIntervalSince1970 * 1000).rounded(.down)), id: id.rawValue)
    }

    /// The page token is the position of the last returned message. It survives new messages appearing at the
    /// top.
    private static func encode(_ key: SortKey) -> PageToken {
        PageToken(Data("\(key.millis)\n\(key.id)".utf8).base64EncodedString())
    }

    private static func decode(_ token: PageToken) throws -> SortKey {
        guard let data = Data(base64Encoded: token.rawValue),
              let string = String(data: data, encoding: .utf8),
              let newline = string.firstIndex(of: "\n"),
              let millis = Int64(string[..<newline])
        else { throw badRequest("Invalid page token") }
        return SortKey(millis: millis, id: String(string[string.index(after: newline)...]))
    }

    static func labelMessageID(_ key: Int) -> RemoteMessageID {
        RemoteMessageID(String(format: "18c%07x", key * 7919))
    }

    static func threadID(_ key: Int) -> RemoteThreadID { RemoteThreadID(String(format: "t%07x", key * 7919)) }

    /// Messages in Trash and Junk are not visible in "Flagged" and "All Mail".
    private static func isVisible(_ location: FakeLocation) -> Bool {
        location != .role(.junk) && location != .role(.trash)
    }

    // MARK: - Laying out the data set by mode

    private struct Layout {
        var mailboxes: [RemoteMailbox]
        var records: [RemoteMessageID: Record]
        var userIDs: [String: RemoteMailboxID]
        var nextUID: [RemoteMailboxID: Int]
    }

    private static func layout(mode: ContainerKind, dataset: FakeDataset) -> Layout {
        var mailboxes: [RemoteMailbox] = []
        var roleIDs: [MailboxRole: RemoteMailboxID] = [:]
        var userIDs: [String: RemoteMailboxID] = [:]

        // System containers. Label mode has no "Archive", folder mode has no virtual "Flagged" and "All".
        let roles: [(MailboxRole, String, String)]
        switch mode {
        case .labels:
            roles = [(.inbox, "INBOX", "Inbox"), (.flagged, "STARRED", "Starred"), (.drafts, "DRAFT", "Drafts"),
                     (.sent, "SENT", "Sent"), (.all, "ALL", "All Mail"), (.junk, "SPAM", "Spam"),
                     (.trash, "TRASH", "Trash")]
        case .folders:
            roles = [(.inbox, "INBOX", "INBOX"), (.drafts, "Drafts", "Drafts"), (.sent, "Sent", "Sent Messages"),
                     (.archive, "Archive", "Archive"), (.junk, "Junk", "Junk"), (.trash, "Trash", "Deleted Messages")]
        }
        for (role, id, name) in roles {
            let mailboxID = RemoteMailboxID(id)
            roleIDs[role] = mailboxID
            mailboxes.append(RemoteMailbox(id: mailboxID, name: name, kind: mode, role: role))
        }
        for (index, path) in dataset.userMailboxes.enumerated() {
            let parts = path.split(separator: "/")
            let parentPath = parts.dropLast().joined(separator: "/")
            let id = RemoteMailboxID(mode == .labels ? "Label_\(index + 1)" : path)
            userIDs[path] = id
            mailboxes.append(RemoteMailbox(id: id, name: String(parts.last ?? Substring(path)), kind: mode,
                                           parentID: parentPath.isEmpty ? nil : userIDs[parentPath]))
        }

        func container(for location: FakeLocation) -> RemoteMailboxID? {
            switch location {
            case let .role(role): roleIDs[role]
            case let .user(path): userIDs[path]
            }
        }

        // Message ids: permanent within the mailbox in label mode, "folder;uid" in folder mode, where uid grows
        // with time.
        var nextUID: [RemoteMailboxID: Int] = [:]
        var records: [RemoteMessageID: Record] = [:]
        let byAge = dataset.messages.sorted { $0.date < $1.date }
        for message in byAge {
            var membership = Set<RemoteMailboxID>()
            let id: RemoteMessageID
            switch mode {
            case .labels:
                id = labelMessageID(message.key)
                if let primary = container(for: message.location) { membership.insert(primary) }
                for label in message.extraLabels { if let labelID = userIDs[label] { membership.insert(labelID) } }
                if isVisible(message.location) {
                    if let all = roleIDs[.all] { membership.insert(all) }
                    if message.isFlagged, let flagged = roleIDs[.flagged] { membership.insert(flagged) }
                }
            case .folders:
                let folder = container(for: message.location) ?? roleIDs[.inbox]!
                let uid = nextUID[folder, default: 1]
                nextUID[folder] = uid + 1
                id = RemoteMessageID("\(folder.rawValue);\(uid)")
                membership.insert(folder)
            }
            records[id] = Record(message: message, mailboxes: membership)
        }

        // Threads: References come from replies, a thread id is set only if the server groups threads (label
        // mode).
        let keyToMessage = Dictionary(uniqueKeysWithValues: dataset.messages.map { ($0.key, $0) })
        for (id, record) in records {
            var chain: [FakeMessage] = []
            var cursor = record.message.replyTo.flatMap { keyToMessage[$0] }
            while let parent = cursor, chain.count < 50 {
                chain.insert(parent, at: 0)
                cursor = parent.replyTo.flatMap { keyToMessage[$0] }
            }
            records[id]?.references = chain.map(\.rfcMessageID)
            if mode == .labels {
                let rootKey = chain.first?.key ?? record.message.key
                records[id]?.threadID = threadID(rootKey)
            }
        }
        return Layout(mailboxes: mailboxes, records: records, userIDs: userIDs, nextUID: nextUID)
    }
}
