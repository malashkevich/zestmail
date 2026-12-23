import Foundation
import Synchronization
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

/// Every engine test runs in both modes.
let modes: [ContainerKind] = [.labels, .folders]

struct TimedOut: Error {}

let owner = EmailAddress(name: "Me", email: "me@example.com")
let ann = EmailAddress(name: "Ann", email: "ann@example.com")

/// `count` messages in Inbox (key 1 is the oldest, odd ones are unread) and one each in the archive and in
/// "Work".
func dataset(_ count: Int = 6, extra: [FakeMessage] = []) -> FakeDataset {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    var messages = (1...count).map { key in
        FakeMessage(key: key, from: ann, to: [owner], subject: "Message \(key)", text: "Text \(key)",
                    date: start.addingTimeInterval(Double(key) * 60), isRead: key % 2 == 0)
    }
    messages.append(FakeMessage(key: 1001, from: ann, to: [owner], subject: "Archived", text: "Old", date: start,
                                location: .role(.archive)))
    messages.append(FakeMessage(key: 1002, from: ann, to: [owner], subject: "Filed", text: "Work", date: start,
                                location: .user("Work")))
    return FakeDataset(owner: owner, userMailboxes: ["Work"], messages: messages + extra)
}

struct Harness {
    let backend: FakeBackend
    let store: Store
    let engine: SyncEngine
    let account: AccountID
    let mode: ContainerKind

    static func configuration() -> EngineConfiguration {
        var configuration = EngineConfiguration()
        configuration.prefetchCount = 0
        configuration.mailboxRefreshInterval = .zero
        configuration.retryBaseDelay = .milliseconds(20)
        configuration.retryMaxDelay = .milliseconds(200)
        return configuration
    }

    init(_ mode: ContainerKind, data: FakeDataset = dataset(), store: Store? = nil, backend: FakeBackend? = nil,
         email: String = owner.email, wrapping wrap: (FakeBackend) -> any MailBackend = { $0 },
         configure: (inout EngineConfiguration) -> Void = { _ in }) async throws {
        self.mode = mode
        self.backend = backend ?? FakeBackend(mode: mode, dataset: data)
        self.store = try store ?? Store.inMemory()
        account = try await self.store.openAccount(kind: "fake", email: email)
        var configuration = Self.configuration()
        configure(&configuration)
        engine = try await SyncEngine(store: self.store, account: account, backend: wrap(self.backend),
                                      configuration: configuration)
    }

    func mailbox(_ role: MailboxRole) async throws -> MailboxItem {
        try #require(try await store.mailbox(of: account, role: role).fetch())
    }

    func mailbox(named name: String) async throws -> MailboxItem {
        try #require(try await store.mailboxes(of: account).fetch().first { $0.name == name })
    }

    /// Where an archived message ends up: labels, "All Mail"; folders, the archive folder.
    func archive() async throws -> MailboxItem { try await mailbox(mode == .labels ? .all : .archive) }

    func list(_ role: MailboxRole = .inbox) async throws -> [MessageRow] {
        try await store.messages(in: mailbox(role).id, limit: 1000).fetch()
    }

    func subjects(_ role: MailboxRole = .inbox) async throws -> [String] { try await list(role).map(\.subject) }

    func row(_ subject: String, in role: MailboxRole = .inbox) async throws -> MessageRow {
        try #require(try await list(role).first { $0.subject == subject })
    }

    /// A message from the database, even if the list has not been scrolled to it yet.
    func known(_ subject: String) async throws -> MessageID {
        try #require(try await store.localIDs([remote(subject)], account: account).first)
    }

    /// The message's current server id.
    func remote(_ subject: String) async throws -> RemoteMessageID {
        try await remoteHeader(subject).id
    }

    func remoteHeader(_ subject: String) async throws -> RemoteHeader {
        // In a single read: in folder mode the id can change between two queries.
        try #require(await backend.headersByMailbox().values.joined().first { $0.subject == subject })
    }

    /// The role of the container the message is in on the server (the "main" one, not counting computed ones).
    func isOnServer(_ subject: String, in role: MailboxRole) async throws -> Bool {
        let id = try #require(await backend.mailboxID(for: role))
        return try await remoteHeader(subject).mailboxes.contains(id)
    }

    func detail(_ id: MessageID) async throws -> MessageDetail? { try await store.message(id).fetch() }

    /// The local database matches the server in everything that concerns opened containers; there are no
    /// unfinished actions.
    func expectConverged(_ roles: [MailboxRole] = [.inbox], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(try await store.pendingActions(of: account).fetch().isEmpty, sourceLocation: sourceLocation)
        for role in roles {
            let remoteID = try #require(await backend.mailboxID(for: role))
            let local = Set(try await list(role).map(Facts.init))
            let remote = Set(await backend.headers(in: remoteID).map(Facts.init))
            #expect(local == remote, "\(role)", sourceLocation: sourceLocation)
        }
        for remote in await backend.currentMailboxes() {
            let local = try #require(try await store.mailboxes(of: account).fetch().first { $0.name == remote.name })
            #expect(local.unreadCount == remote.unreadCount, "unread \(remote.name)", sourceLocation: sourceLocation)
            #expect(local.totalCount == remote.totalCount, "total \(remote.name)", sourceLocation: sourceLocation)
        }
    }
}

struct Facts: Hashable {
    var subject: String, isRead: Bool, isFlagged: Bool
    init(_ row: MessageRow) { subject = row.subject; isRead = row.isRead; isFlagged = row.isFlagged }
    init(_ header: RemoteHeader) { subject = header.subject; isRead = header.isRead; isFlagged = header.isFlagged }
}

/// Waits until the condition becomes true.
func eventually(_ what: Comment? = nil, timeout: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation,
                _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record(what ?? "condition was not met in time", sourceLocation: sourceLocation)
    throw TimedOut()
}

func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "zest-engine-\(UUID().uuidString)", directoryHint: .isDirectory)
}

func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

/// A wrapper that holds back responses already received: this models "the response was assembled before the
/// action but arrived after it".
actor HoldingBackend: MailBackend {
    enum Operation { case changes, page, apply, search }
    nonisolated let base: FakeBackend
    nonisolated let capabilities: BackendCapabilities
    private var armed: Set<Operation> = []
    private var held: [Operation: CheckedContinuation<Void, Never>] = [:]
    private var sendFailures: [any Error] = []
    private var copyFailures: [any Error] = []
    /// What `saveSentCopy` was asked to save, without the failed requests.
    private(set) var sentCopies: [Data] = []
    private(set) var copyRequests = 0

    init(_ base: FakeBackend) { self.base = base; capabilities = base.capabilities }

    /// Hold the operation's next response until `release`. For changes, only a response for a known cursor.
    func hold(_ operation: Operation) { armed.insert(operation) }
    func isHolding(_ operation: Operation) -> Bool { held[operation] != nil }
    func release(_ operation: Operation) { held.removeValue(forKey: operation)?.resume() }

    /// The next sends fail before the server gets anything.
    func failSends(_ errors: [any Error]) { sendFailures = errors }

    /// The next copies for Sent fail.
    func failCopies(_ errors: [any Error]) { copyFailures = errors }

    private func pause(_ operation: Operation) async {
        guard armed.remove(operation) != nil else { return }
        await withCheckedContinuation { held[operation] = $0 }
    }

    func listMailboxes() async throws -> [RemoteMailbox] { try await base.listMailboxes() }
    func changes(in scope: SyncScope, since cursor: SyncCursor?, limit: Int) async throws -> ChangeBatch {
        let batch = try await base.changes(in: scope, since: cursor, limit: limit)
        if cursor != nil { await pause(.changes) }
        return batch
    }
    func page(of mailbox: RemoteMailboxID, before token: PageToken?, limit: Int) async throws -> HeaderPage {
        let page = try await base.page(of: mailbox, before: token, limit: limit)
        await pause(.page)
        return page
    }
    func apply(_ mutation: Mutation) async throws {
        try await base.apply(mutation)
        await pause(.apply)
    }
    func fetchRaw(_ id: RemoteMessageID) async throws -> Data { try await base.fetchRaw(id) }
    func send(_ rfc822: Data, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        if !sendFailures.isEmpty { throw sendFailures.removeFirst() }
        return try await base.send(rfc822, replyingTo: thread)
    }
    func saveSentCopy(_ rfc822: Data) async throws {
        copyRequests += 1
        if !copyFailures.isEmpty { throw copyFailures.removeFirst() }
        sentCopies.append(rfc822)
    }
    func findSent(rfcMessageID: String) async throws -> RemoteMessageID? { try await base.findSent(rfcMessageID: rfcMessageID) }
    func saveDraft(_ rfc822: Data, replacing: RemoteMessageID?, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        try await base.saveDraft(rfc822, replacing: replacing, replyingTo: thread)
    }
    func deleteDraft(_ id: RemoteMessageID) async throws { try await base.deleteDraft(id) }
    func search(_ query: RemoteQuery, page: PageToken?) async throws -> SearchPage {
        let found = try await base.search(query, page: page)
        await pause(.search)
        return found
    }
    func fetchHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteHeader] { try await base.fetchHeaders(ids) }
    nonisolated func events() -> AsyncStream<BackendEvent> { base.events() }
}
