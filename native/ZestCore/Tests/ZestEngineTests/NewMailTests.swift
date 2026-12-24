import Foundation
import Synchronization
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

/// Collects announcements from the moment it is created.
final class Announcements: Sendable {
    private let state = Mutex<[[MessageID]]>([])
    private let task: Mutex<Task<Void, Never>?> = Mutex(nil)

    init(_ engine: SyncEngine) {
        let stream = engine.newMail()
        task.withLock { $0 = Task { [weak self] in for await ids in stream { self?.state.withLock { $0.append(ids) } } } }
    }
    deinit { task.withLock { $0?.cancel() } }

    var portions: [[MessageID]] { state.withLock { $0 } }

    /// Announcements are asynchronous: a marker message shows that everything before it has been delivered.
    func subjects(_ h: Harness) async throws -> [[String]] {
        let marker = "Marker \(UUID().uuidString)"
        try await h.backend.deliver(from: ann, subject: marker, date: Date())
        try await h.engine.refresh()
        let id = try await h.row(marker).id
        try await eventually("the marker is announced") { portions.contains { $0.contains(id) } }
        var result: [[String]] = []
        for portion in portions {
            let subjects = try await h.store.rows(portion.filter { $0 != id }).fetch().map(\.subject)
            if !subjects.isEmpty { result.append(subjects.filter { !$0.hasPrefix("Marker") }) }
        }
        return result.filter { !$0.isEmpty }
    }
}

@Suite struct NewMail {
    @Test(arguments: modes) func firstLoadAndOlderPagesAreSilent(mode: ContainerKind) async throws {
        // Recent unread mail: the date alone must not make it new.
        let recent = (100..<130).map {
            FakeMessage(key: $0, from: ann, to: [owner], subject: "Recent \($0)", text: "", date: Date().addingTimeInterval(Double($0) - 200),
                        isRead: false)
        }
        let h = try await Harness(mode, data: dataset(extra: recent), configure: { $0.pageSize = 10 })
        let new = Announcements(h.engine)
        try await h.engine.refresh()
        while try await h.engine.loadMore(h.mailbox(.inbox).id) {}
        try await h.engine.refresh()
        #expect(try await new.subjects(h).isEmpty)
    }

    @Test(arguments: modes) func arrivalIsAnnouncedOnce(mode: ContainerKind) async throws {
        let h = try await Harness(mode, configure: { $0.changesLimit = 1 })
        let new = Announcements(h.engine)
        try await h.engine.refresh()
        let start = Date()
        try await h.backend.deliver(subject: "First", date: start)
        try await h.backend.deliver(subject: "Second", date: start.addingTimeInterval(1))
        try await h.engine.refresh()
        // Changes of a known message and polling again say nothing new.
        try await h.backend.remoteSetFlagged(h.remote("First"), true)
        try await h.engine.refresh()
        try await h.backend.remoteSetRead(h.remote("First"), true)
        try await h.engine.refresh()
        try await h.backend.remoteSetRead(h.remote("First"), false)
        try await h.engine.refresh()
        // One pass is one portion, even if the server split it.
        #expect(try await new.subjects(h) == [["First", "Second"]])
    }

    @Test(arguments: modes) func relaunchCatchesUpWithoutRepeats(mode: ContainerKind) async throws {
        let first = try await Harness(mode)
        let before = Announcements(first.engine)
        try await first.engine.refresh()
        try await first.backend.deliver(subject: "Known", date: Date())
        try await first.engine.refresh()
        try await eventually { before.portions.count == 1 }
        // Arrived while the app was closed.
        try await first.backend.deliver(subject: "Missed", date: Date())
        let second = try await Harness(mode, store: first.store, backend: first.backend)
        let after = Announcements(second.engine)
        try await second.engine.refresh()
        #expect(try await after.subjects(second) == [["Missed"]])
    }

    @Test(arguments: modes) func ownReadAndFiledMailIsSilent(mode: ContainerKind) async throws {
        let sent = FakeMessage(key: 60, from: EmailAddress(email: "Second@Example.com"), to: [ann], subject: "Alias", text: "",
                               date: Date(timeIntervalSince1970: 1_700_000_000), location: .role(.sent))
        let h = try await Harness(mode, data: dataset(extra: [sent]), configure: { $0.eagerRoles = [.inbox, .sent] })
        let new = Announcements(h.engine)
        try await h.engine.refresh()
        try await h.engine.open(h.mailbox(named: "Work").id)
        try await h.backend.deliver(from: EmailAddress(email: "ME@example.com"), subject: "To myself", date: Date())
        try await h.backend.deliver(from: EmailAddress(email: "second@example.com"), subject: "From my alias", date: Date())
        try await h.backend.deliver(subject: "Read elsewhere", date: Date(), isRead: true)
        try await h.backend.deliver(subject: "Filed", date: Date(), to: h.backend.mailboxID(forPath: "Work"))
        try await h.backend.deliver(from: EmailAddress(email: "second@example.com"), subject: "Sent", date: Date(), to: h.backend.mailboxID(for: .sent))
        try await h.engine.refresh()
        #expect(try await new.subjects(h).isEmpty)
    }

    @Test(arguments: modes) func sendingIsSilent(mode: ContainerKind) async throws {
        let h = try await Harness(mode, configure: { $0.undoSendDelay = .zero })
        let new = Announcements(h.engine)
        try await h.engine.refresh()
        let draft = try await h.engine.createDraft(DraftContent(to: [owner], subject: "Outgoing", html: "<p>Hi</p>"))
        try await h.engine.send(draft)
        try await h.engine.flushDrafts()
        #expect(await h.backend.callCount(.send) == 1)
        try await h.engine.refresh()
        #expect(try await new.subjects(h).isEmpty)
    }

    /// Another client touched old mail this Mac has not loaded, or brought a message back from the archive.
    @Test(arguments: modes) func oldMailIsNotNew(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(25), configure: { $0.pageSize = 10 })
        let new = Announcements(h.engine)
        try await h.engine.refresh()
        try await h.backend.remoteSetRead(h.remote("Message 2"), false)
        try await h.backend.remoteSetRead(h.remote("Archived"), false)
        try await h.backend.remoteMove(h.remote("Archived"), to: #require(await h.backend.mailboxID(for: .inbox)))
        try await h.engine.refresh()
        #expect(try await new.subjects(h).isEmpty)
    }

    /// Moving a message between folders is not an arrival, however recent it is.
    @Test(arguments: modes) func movedMailIsNotNew(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        try await h.engine.open(h.mailbox(named: "Work").id)
        try await h.backend.deliver(subject: "Fresh", date: Date(), to: h.backend.mailboxID(forPath: "Work"))
        try await h.engine.refresh()
        let new = Announcements(h.engine)
        try await h.backend.remoteMove(h.remote("Fresh"), to: #require(await h.backend.mailboxID(for: .inbox)))
        try await h.engine.refresh()
        #expect(try await h.subjects().contains("Fresh"))
        #expect(try await new.subjects(h).isEmpty)
    }

    @Test(arguments: modes) func rebuildIsSilent(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        let new = Announcements(h.engine)
        try await h.engine.refresh()
        try await h.backend.deliver(subject: "Behind a stale cursor", date: Date())
        await h.backend.expireHistory()
        try await h.engine.refresh()
        #expect(try await h.subjects().first == "Behind a stale cursor")
        #expect(try await new.subjects(h).isEmpty)
    }

    /// The network dropped in the middle: what was already read is announced when the pass is completed.
    @Test(arguments: modes) func interruptedPassAnnouncesLater(mode: ContainerKind) async throws {
        let h = try await Harness(mode, configure: { $0.changesLimit = 1 })
        let new = Announcements(h.engine)
        try await h.engine.refresh()
        try await h.backend.deliver(subject: "One", date: Date())
        try await h.backend.deliver(subject: "Two", date: Date().addingTimeInterval(1))
        let flaky = h.backend
        await flaky.injectFailure(.offline, for: .changes)
        await #expect(throws: BackendError.self) { try await h.engine.refresh() }
        try await h.engine.refresh()
        #expect(try await new.subjects(h).flatMap { $0 } == ["One", "Two"])
    }
}
