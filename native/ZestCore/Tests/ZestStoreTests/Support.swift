import Foundation
import ZestCore
@testable import ZestStore

struct Box {
    let store: Store
    let account: AccountID
    let ids: [String: MailboxID]
    subscript(name: String) -> MailboxID { ids[name]! }
}

let labelCapabilities = BackendCapabilities(containerKind: .labels, serverThreads: true, syncScope: .account,
                                            keepsSentCopy: true, customLabels: true)
let folderCapabilities = BackendCapabilities(containerKind: .folders, serverThreads: false, syncScope: .mailbox,
                                             keepsSentCopy: false, customLabels: false)

func makeBox(_ kind: ContainerKind = .labels, store: Store? = nil, counts: Bool = false,
             email: String = "me@example.com") async throws -> Box {
    let store = try store ?? Store.inMemory()
    let account = try await store.openAccount(kind: "test", email: email)
    try await store.prepare(account, capabilities: kind == .labels ? labelCapabilities : folderCapabilities)
    let roles: [(String, MailboxRole?)] = [("inbox", .inbox), ("archive", kind == .labels ? .all : .archive),
                                           ("trash", .trash), ("work", nil)]
    try await store.replaceMailboxes(roles.map {
        RemoteMailbox(id: .init($0.0), name: $0.0, kind: kind, role: $0.1, parentID: $0.0 == "work" ? .init("inbox") : nil,
                      unreadCount: counts ? 10 : nil, totalCount: counts ? 20 : nil)
    }, account: account, updateCounts: true)
    let map = try await store.mailboxMap(of: account)
    return Box(store: store, account: account,
               ids: Dictionary(uniqueKeysWithValues: map.map { ($0.key.rawValue, $0.value) }))
}

func header(_ id: String, in mailboxes: [String] = ["inbox"], date: TimeInterval = 1000, subject: String = "Subject",
            read: Bool = true, rfc: String? = nil, refs: [String] = [], thread: String? = nil,
            from: EmailAddress = .init(name: "Ann", email: "ann@example.com"), preview: String = "Preview") -> RemoteHeader {
    RemoteHeader(id: .init(id), threadID: thread.map { .init($0) }, mailboxes: mailboxes.map { .init($0) },
                 rfcMessageID: rfc ?? "\(id)@x", inReplyTo: refs.last, references: refs, from: [from],
                 to: [.init(email: "me@example.com")], subject: subject, preview: preview,
                 date: Date(timeIntervalSince1970: date), isRead: read)
}

extension Box {
    func changes(_ upserts: [RemoteHeader] = [], removing: [String] = []) async throws {
        try await store.apply(ChangeBatch(upserts: upserts, removals: removing.map { .init($0) },
                                          nextCursor: SyncCursor(rawValue: Data("c".utf8))),
                              scope: .account, account: account)
    }

    @discardableResult
    func page(_ headers: [RemoteHeader], in mailbox: String = "inbox", next: String? = nil) async throws -> Int {
        try await store.apply(HeaderPage(headers: headers, nextToken: next.map { .init($0) }), mailbox: self[mailbox],
                              requested: nil, account: account)
    }

    func list(_ mailbox: String = "inbox") async throws -> [MessageRow] {
        try await store.messages(in: self[mailbox], limit: 1000).fetch()
    }

    func item(_ mailbox: String = "inbox") async throws -> MailboxItem {
        try await store.mailbox(self[mailbox]).fetch()!
    }
}

func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "zest-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
}

func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

struct TimedOut: Error {}

/// Waits for the first observed value that satisfies the condition.
func firstValue<V>(_ query: StoreQuery<V>, timeout: Duration = .seconds(5),
                   where matches: @escaping @Sendable (V) -> Bool) async throws -> V {
    try await withThrowingTaskGroup(of: V.self) { group in
        group.addTask {
            for try await value in query.values where matches(value) { return value }
            throw TimedOut()
        }
        group.addTask { try await Task.sleep(for: timeout); throw TimedOut() }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
