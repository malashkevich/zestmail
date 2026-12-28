import Foundation
import Synchronization
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

/// Records which bodies are asked for and how, and can hold back the ones asked for in advance.
private actor BodyBackend: MailBackend {
    enum Request: Hashable { case opened, nearby, ahead }
    nonisolated let base: FakeBackend
    nonisolated let capabilities: BackendCapabilities
    private(set) var requests: [(subject: String, kind: Request)] = []
    private(set) var mostAtOnce = 0
    private var running = 0
    private var holds: Set<Request> = []
    private var heldSubject: String?

    init(_ base: FakeBackend) { self.base = base; capabilities = base.capabilities }

    /// Requests of these kinds get no answer until the next call without them.
    func hold(_ kinds: Set<Request>) { holds = kinds }
    func hold(_ subject: String) { heldSubject = subject }
    func subjects(_ kind: Request) -> [String] { requests.filter { $0.kind == kind }.map(\.subject) }

    private func body(_ id: RemoteMessageID, _ kind: Request) async throws -> Data {
        let subject = await base.header(for: id)?.subject ?? "?"
        requests.append((subject, kind))
        running += 1
        defer { running -= 1 }
        mostAtOnce = max(mostAtOnce, running)
        while holds.contains(kind) || subject == heldSubject { try await Task.sleep(for: .milliseconds(2)) }
        return try await base.fetchRaw(id)
    }

    func fetchRaw(_ id: RemoteMessageID) async throws -> Data { try await body(id, .opened) }
    func fetchRaw(_ id: RemoteMessageID, urgency: FetchUrgency) async throws -> Data { try await body(id, urgency == .nearby ? .nearby : .ahead) }

    func listMailboxes() async throws -> [RemoteMailbox] { try await base.listMailboxes() }
    func changes(in scope: SyncScope, since cursor: SyncCursor?, limit: Int) async throws -> ChangeBatch {
        try await base.changes(in: scope, since: cursor, limit: limit)
    }
    func page(of mailbox: RemoteMailboxID, before token: PageToken?, limit: Int) async throws -> HeaderPage {
        try await base.page(of: mailbox, before: token, limit: limit)
    }
    func apply(_ mutation: Mutation) async throws { try await base.apply(mutation) }
    func send(_ rfc822: Data, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID { try await base.send(rfc822, replyingTo: thread) }
    func findSent(rfcMessageID: String) async throws -> RemoteMessageID? { try await base.findSent(rfcMessageID: rfcMessageID) }
    func saveDraft(_ rfc822: Data, replacing: RemoteMessageID?, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        try await base.saveDraft(rfc822, replacing: replacing, replyingTo: thread)
    }
    func deleteDraft(_ id: RemoteMessageID) async throws { try await base.deleteDraft(id) }
    func search(_ query: RemoteQuery, page: PageToken?) async throws -> SearchPage { try await base.search(query, page: page) }
    func fetchHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteHeader] { try await base.fetchHeaders(ids) }
    nonisolated func events() -> AsyncStream<BackendEvent> { base.events() }
}

private extension Harness {
    var bodies: BodyBackend { get async { await engine.backend as! BodyBackend } }

    static func watching(_ mode: ContainerKind, _ data: FakeDataset = dataset(),
                         configure: (inout EngineConfiguration) -> Void = { _ in }) async throws -> Harness {
        try await Harness(mode, data: data, wrapping: { BodyBackend($0) }, configure: configure)
    }

    /// Returns when there is an Inbox to look into.
    func start() async throws {
        try await engine.start()
        try await eventually { try await store.mailbox(of: account, role: .inbox).fetch() != nil }
    }

    func isLoaded(_ subject: String) async throws -> Bool { try await detail(row(subject).id)?.bodyState == .loaded }
    func loadedCount() async throws -> Int {
        var count = 0
        for row in try await list() where try await detail(row.id)?.bodyState == .loaded { count += 1 }
        return count
    }
}

private func numbers(_ values: Int...) -> [String] { values.map { "Message \($0)" } }

/// Loading in advance has a low priority: on a busy Mac it takes its time.
private func eventually(_ condition: () async throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    try await ZestEngineTests.eventually(timeout: .seconds(40), sourceLocation: sourceLocation, condition)
}

@Suite(.timeLimit(.minutes(2))) struct PrefetchTests {
    // MARK: What and in what order

    /// Odd ones are unread. The window is by date: an old unread message does not push out a new one that has been read.
    @Test(arguments: modes) func unreadFirstThenNewest(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(10)) { $0.prefetchCount = 6; $0.prefetchConcurrency = 1 }
        try await h.start()
        try await eventually { try await h.loadedCount() == 6 }
        #expect(await h.bodies.subjects(.ahead) == numbers(9, 7, 5, 10, 8, 6))
        #expect(await h.bodies.requests.count == 6)
        await h.engine.stop()
    }

    @Test(arguments: modes) func asManyAtOnceAsTheBackendAdvises(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(20)) { $0.prefetchCount = 20 }
        await h.backend.setDelay(.milliseconds(5))
        try await h.start()
        try await eventually { try await h.loadedCount() == 20 }
        #expect(await h.bodies.mostAtOnce == (mode == .labels ? 3 : 1))
        await h.engine.stop()
    }

    @Test(arguments: modes) func theMailboxOnTheScreenGoesFirst(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(10)) { $0.prefetchCount = 10; $0.prefetchConcurrency = 1 }
        await h.bodies.hold([.ahead])
        try await h.start()
        try await eventually { await h.bodies.requests.count == 1 }
        let work = try await h.mailbox(named: "Work").id, archive = try await h.archive().id
        try await h.engine.open(work)
        try await eventually { await h.engine.prefetchPlan == nil }
        await h.bodies.hold([])
        try await eventually { await h.bodies.requests.count == 11 }
        #expect(await h.bodies.subjects(.ahead)[1] == "Filed")

        // Nobody looks at it any more.
        try await h.backend.deliver(subject: "More work", to: h.backend.mailboxID(forPath: "Work"))
        try await h.engine.open(archive)
        try await eventually { await h.bodies.subjects(.ahead).contains("Archived") }
        try await h.engine.refresh()
        try await eventually { await !h.engine.isPrefetching }
        #expect(await !h.bodies.subjects(.ahead).contains("More work") || mode == .labels) // "All Mail" has it
        await h.engine.stop()
    }

    @Test(arguments: modes) func olderPagesWidenIt(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(12)) { $0.prefetchCount = 8; $0.pageSize = 5 }
        try await h.start()
        try await eventually { try await h.loadedCount() == 5 }
        try await h.engine.loadMore(h.mailbox(.inbox).id)
        try await eventually { try await h.loadedCount() == 8 }
        await h.engine.stop()
    }

    @Test(arguments: modes) func largeMessagesWaitToBeOpened(mode: ContainerKind) async throws {
        let big = FakeMessage(key: 70, from: ann, to: [owner], subject: "Big", text: String(repeating: "long ", count: 4000),
                              date: Date(timeIntervalSince1970: 1_700_200_000))
        let h = try await Harness.watching(mode, dataset(extra: [big])) { $0.prefetchCount = 50; $0.prefetchMaxSize = 10_000 }
        try await h.start()
        try await eventually { try await h.loadedCount() == 6 }
        try await eventually { await !h.engine.isPrefetching }
        #expect(await !h.bodies.requests.contains { $0.subject == "Big" })
        try await h.engine.loadBody(h.row("Big").id)
        #expect(try await h.isLoaded("Big"))
        await h.engine.stop()
    }

    // MARK: What the user opens

    /// Requests in advance get no answer at all, as when they wait for the server's quota.
    @Test(arguments: modes) func openedMessageWaitsForNothing(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(10)) { $0.prefetchCount = 10; $0.prefetchConcurrency = 2 }
        await h.bodies.hold([.ahead])
        try await h.start()
        try await eventually { await h.bodies.requests.count == 2 }
        try await h.engine.loadBody(h.row("Message 2").id)
        // This one is among those without an answer.
        try await h.engine.loadBody(h.row("Message 9").id)
        #expect(await h.bodies.subjects(.opened) == numbers(2, 9))
        #expect(try await h.isLoaded("Message 9"))
        // The late answer does not replace the body.
        let file = try await h.detail(h.row("Message 9").id)?.body?.rawURL
        await h.bodies.hold([])
        try await eventually { try await h.loadedCount() == 10 }
        #expect(try await h.detail(h.row("Message 9").id)?.body?.rawURL == file)
        await h.engine.stop()
    }

    @Test(arguments: modes) func openedMessageOnItsWayIsNotAskedForTwice(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode) { $0.prefetchCount = 1; $0.prefetchGrace = .seconds(20) }
        await h.bodies.hold([.ahead])
        try await h.start()
        try await eventually { await h.bodies.requests.count == 1 }
        let id = try await h.row("Message 6").id
        let opening = Task { try await h.engine.loadBody(id) }
        try await Task.sleep(for: .milliseconds(30))
        await h.bodies.hold([])
        try await opening.value
        #expect(try await h.isLoaded("Message 6"))
        #expect(await h.bodies.requests.count == 1)
        await h.engine.stop()
    }

    /// Nothing new starts while the user waits.
    @Test(arguments: modes) func givesWay(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(10)) { $0.prefetchCount = 9; $0.prefetchConcurrency = 1 }
        await h.bodies.hold([.ahead, .opened])
        try await h.start()
        try await eventually { await h.bodies.requests.count == 1 }
        let id = try await h.row("Message 1").id
        let opening = Task { try await h.engine.loadBody(id) }
        try await eventually { await h.bodies.requests.count == 2 }
        await h.bodies.hold([.opened])
        try await Task.sleep(for: .milliseconds(80))
        #expect(await h.bodies.requests.count == 2)
        await h.bodies.hold([])
        try await opening.value
        try await eventually { try await h.loadedCount() == 10 }
        await h.engine.stop()
    }

    // MARK: Neighbours

    @Test(arguments: modes) func neighboursGoBeforeTheRest(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(20)) { $0.prefetchCount = 5; $0.prefetchConcurrency = 1; $0.prefetchReach = 2 }
        await h.bodies.hold([.ahead])
        try await h.start()
        try await eventually { await h.bodies.requests.count == 1 }
        // The order is the one on the screen, not that of the dates.
        var order: [MessageID] = []
        for subject in numbers(1, 8, 3, 10, 5, 12) { order.append(try await h.row(subject).id) }
        await h.engine.prefetch(around: order[2], in: order)
        try await eventually { await h.bodies.subjects(.nearby).count == 4 }
        try await eventually { try await h.isLoaded("Message 1") }
        #expect(await h.bodies.subjects(.nearby) == numbers(10, 8, 5, 1))
        #expect(try await !h.isLoaded("Message 3"))
        #expect(try await !h.isLoaded("Message 12"))

        // At the end of the list, with some of them loaded already.
        await h.engine.prefetch(around: order[5], in: order)
        await h.engine.prefetch(around: MessageID(rawValue: 9999), in: order)
        await h.engine.prefetch(around: order[0], in: order)
        try await eventually { try await h.isLoaded("Message 3") }
        #expect(await h.bodies.subjects(.nearby) == numbers(10, 8, 5, 1, 3))
        await h.engine.stop()
    }

    /// The user has walked on: what was not started yet is dropped.
    @Test(arguments: modes) func newNeighboursReplaceTheOldOnes(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(20)) { $0.prefetchConcurrency = 1; $0.prefetchReach = 2 }
        try await h.start()
        try await eventually { try await h.list().count == 20 }
        await h.bodies.hold([.nearby])
        let order = try await h.list().map(\.id)
        await h.engine.prefetch(around: order[5], in: order)
        await h.engine.prefetch(around: order[15], in: order)
        await h.bodies.hold([])
        try await eventually { try await h.loadedCount() == 5 }
        try await eventually { await !h.engine.isPrefetching }
        #expect(await h.bodies.subjects(.nearby) == numbers(14, 4, 6, 3, 7))
        await h.engine.stop()
    }

    // MARK: Failures

    @Test(arguments: modes) func failingMessageIsLeftAlone(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode) { $0.prefetchCount = 1 }
        await h.backend.setPersistentFailure(.server(status: 500, message: ""), for: [.fetchRaw])
        try await h.start()
        try await eventually { await h.bodies.requests.count == 1 }
        for _ in 0..<5 {
            try await h.engine.refresh()
            try await eventually { await !h.engine.isPrefetching }
        }
        #expect(await h.bodies.requests.count == 2)
        // Opening it is an attempt all the same.
        await h.backend.clearFailures()
        try await h.engine.loadBody(h.row("Message 6").id)
        #expect(try await h.isLoaded("Message 6"))
        await h.engine.stop()
    }

    @Test(arguments: modes) func stopsWithoutConnectionAndGoesOn(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(20)) { $0.prefetchCount = 20; $0.prefetchConcurrency = 1 }
        await h.backend.setPersistentFailure(.offline, for: [.fetchRaw])
        try await h.start()
        try await eventually { h.engine.status.lastSyncedAt != nil }
        try await eventually { await h.engine.prefetchInterrupted }
        try await eventually { await !h.engine.isPrefetching }
        // One after each success of the synchronization, not one for every message.
        let count = await h.bodies.requests.count
        #expect(count <= 3)
        let order = try await h.list().map(\.id)
        await h.engine.prefetch(around: order[3], in: order)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await h.bodies.requests.count == count)
        await h.backend.clearFailures()
        try await h.engine.refresh()
        try await eventually { try await h.loadedCount() == 20 }
        await h.engine.stop()
    }

    @Test(arguments: modes) func serverInTroubleIsLeftAlone(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(20)) { $0.prefetchCount = 20; $0.prefetchConcurrency = 1 }
        await h.backend.setPersistentFailure(.server(status: 503, message: ""), for: [.fetchRaw])
        try await h.start()
        try await eventually { h.engine.status.lastSyncedAt != nil }
        try await eventually { await h.engine.prefetchInterrupted }
        try await eventually { await !h.engine.isPrefetching }
        #expect(await h.bodies.requests.count <= 9, "three after each success of the synchronization")
        await h.engine.stop()
    }

    // MARK: Saving

    /// The headers say nothing about mailing lists, so every body changes its row.
    @Test(arguments: modes) func manyBodiesAreFewChangesOfTheList(mode: ContainerKind) async throws {
        let start = Date(timeIntervalSince1970: 1_700_100_000)
        let letters = (0..<60).map { index in
            FakeMessage(key: 100 + index, from: ann, to: [owner], subject: "Letter \(index)", text: "Text", date: start.addingTimeInterval(Double(index) * 60),
                        headerLines: FakeMessage.listHeader(id: "letter.example", links: ["https://list.example/u"]))
        }
        let h = try await Harness.watching(mode, dataset(extra: letters)) { 
            $0.prefetchCount = 66; $0.pageSize = 100; $0.prefetchBatchAge = .seconds(600)
        }
        await h.backend.setHeadersHaveLists(false)
        await h.bodies.hold([.ahead])
        try await h.start()
        try await eventually { try await h.list().count == 66 }
        try await eventually { await !h.bodies.requests.isEmpty }
        let changes = Mutex(0), query = h.store.messages(in: try await h.mailbox(.inbox).id, limit: 1000)
        let watching = Task { for try await _ in query.values { changes.withLock { $0 += 1 } } }
        try await eventually { changes.withLock { $0 } == 1 }
        await h.bodies.hold([])
        try await eventually { try await h.list().count(where: \.isBulk) == 60 }
        try await eventually { await !h.engine.isPrefetching }
        try await Task.sleep(for: .milliseconds(100))
        // Three full batches and what is left, after the first value.
        #expect(changes.withLock { $0 } <= 6)
        #expect(try await h.loadedCount() == 66)
        watching.cancel()
        await h.engine.stop()
    }

    /// Between the download and the database a body can be opened, and it is not lost when the engine stops.
    @Test(arguments: modes) func unsavedBodiesAreAtHand(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(10)) { $0.prefetchCount = 10; $0.prefetchConcurrency = 2 }
        // While this one is on its way, the others wait for a full batch.
        await h.bodies.hold("Message 7")
        try await h.start()
        try await eventually { await h.engine.unsavedBodies.count == 9 }
        #expect(try await h.loadedCount() == 0)
        try await h.engine.loadBody(h.row("Message 2").id)
        #expect(try await h.isLoaded("Message 2"))
        #expect(await h.bodies.requests.count == 10)
        await h.engine.stop()
        #expect(try await h.loadedCount() == 9)
        #expect(await h.engine.unsavedBodies.isEmpty)
    }

    @Test(arguments: modes) func neighboursDoNotWaitForABatch(mode: ContainerKind) async throws {
        let h = try await Harness.watching(mode, dataset(10)) { $0.prefetchCount = 10; $0.prefetchConcurrency = 1; $0.prefetchReach = 1 }
        await h.bodies.hold("Message 9")
        try await h.start()
        try await eventually { await h.bodies.requests.count == 1 }
        let order = try await h.list().map(\.id)
        await h.engine.prefetch(around: order[5], in: order)
        try await eventually { try await h.isLoaded("Message 4") }
        try await eventually { try await h.isLoaded("Message 6") }
        await h.engine.stop()
    }
}
