import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

@Suite struct Syncing {
    @Test(arguments: modes) func firstSync(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        #expect(try await h.subjects() == (1...6).reversed().map { "Message \($0)" })
        try await h.expectConverged()
        // The other containers are known but not loaded until they are opened.
        let work = try await h.mailbox(named: "Work")
        #expect(work.totalCount == 1)
        #expect(try await !h.store.paging(of: work.id).fetch().firstPageLoaded)
        #expect(await h.backend.callCount(.page) == 1)
        try await h.engine.open(work.id)
        #expect(try await h.store.messages(in: work.id, limit: 10).fetch().map(\.subject) == ["Filed"])
        #expect(try await h.store.paging(of: work.id).fetch() == MailboxPaging(firstPageLoaded: true, reachedEnd: true))
        #expect(h.engine.status.connection == .online && h.engine.status.lastSyncedAt != nil)
    }

    @Test(arguments: modes) func incrementalChanges(mode: ContainerKind) async throws {
        let h = try await Harness(mode, configure: { $0.changesLimit = 1 })
        try await h.engine.refresh()
        try await h.engine.open(h.mailbox(named: "Work").id)
        let pages = await h.backend.callCount(.page)
        let moved = try await h.row("Message 4")

        try await h.backend.deliver(subject: "New")
        try await h.backend.remoteSetRead(h.remote("Message 1"), true)
        try await h.backend.remoteSetFlagged(h.remote("Message 2"), true)
        try await h.backend.remoteDelete(h.remote("Message 3"))
        try await h.backend.remoteMove(h.remote("Message 4"), to: #require(await h.backend.mailboxID(forPath: "Work")))
        // Appeared and disappeared: the removal of a message we never saw.
        try await h.backend.remoteDelete(h.backend.deliver(subject: "Ghost"))
        try await h.engine.refresh()

        #expect(try await h.subjects() == ["New", "Message 6", "Message 5", "Message 2", "Message 1"])
        try await h.expectConverged()
        // A moved message is the same database row.
        let work = try await h.store.messages(in: h.mailbox(named: "Work").id, limit: 10).fetch()
        #expect(work.map(\.id).contains(moved.id) && work.count == 2)
        // Only the changes are downloaded.
        #expect(await h.backend.callCount(.page) == pages)
    }

    @Test(arguments: modes) func paging(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(25), configure: { $0.pageSize = 10 })
        try await h.engine.refresh()
        let inbox = try await h.mailbox(.inbox)
        #expect(try await h.list().count == 10)
        #expect(inbox.totalCount == 25)
        // A new message between pages does not disturb paging.
        try await h.backend.deliver(subject: "New")
        #expect(try await h.engine.loadMore(inbox.id))
        #expect(try await h.list().count == 20)
        #expect(try await !h.engine.loadMore(inbox.id))
        #expect(try await h.list().count == 25)
        #expect(try await h.store.paging(of: inbox.id).fetch().reachedEnd)
        let calls = await h.backend.callCount(.page)
        #expect(try await !h.engine.loadMore(inbox.id))
        #expect(await h.backend.callCount(.page) == calls)
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    @Test(arguments: modes) func pagingResumesAfterRestart(mode: ContainerKind) async throws {
        let first = try await Harness(mode, data: dataset(25), configure: { $0.pageSize = 10 })
        try await first.engine.refresh()
        let second = try await Harness(mode, store: first.store, backend: first.backend, configure: { $0.pageSize = 10 })
        try await second.engine.loadMore(second.mailbox(.inbox).id)
        #expect(try await second.list().count == 20)
    }

    @Test(arguments: modes) func expiredPageTokenRestartsWalk(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(25), configure: { $0.pageSize = 10 })
        try await h.engine.refresh()
        await h.backend.injectFailure(.server(status: 400, message: "Invalid page token"), for: .page)
        try await h.engine.loadMore(h.mailbox(.inbox).id)
        #expect(try await h.list().count == 20)
    }

    @Test(arguments: modes) func resetRequired(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(25), configure: { $0.pageSize = 10 })
        try await h.engine.refresh()
        try await h.engine.loadMore(h.mailbox(.inbox).id)
        let kept = try await h.row("Message 20"), pending = try await h.row("Message 19")
        // The action waits for the network while the history on the server is lost.
        await h.backend.setPersistentFailure(.offline, for: [.apply])
        try await h.engine.perform(.setFlagged([pending.id], true))
        try await h.backend.remoteDelete(h.remote("Message 24"))
        try await h.backend.remoteSetRead(h.remote("Message 23"), true)
        try await h.backend.deliver(subject: "New")
        await h.backend.expireHistory()
        try await h.engine.refresh()

        let subjects = try await h.subjects()
        #expect(subjects.first == "New" && !subjects.contains("Message 24"))
        #expect(try await h.row("Message 23").isRead)
        #expect(try await h.row("Message 20").id == kept.id)
        let survived = try await h.row("Message 19")
        #expect(survived.id == pending.id && survived.isFlagged)
        #expect(try await h.store.pendingActions(of: h.account).fetch().count == 1)

        await h.backend.clearFailures()
        try await h.engine.sendPendingActions()
        #expect(try await h.remoteHeader("Message 19").isFlagged)
        while try await h.engine.loadMore(h.mailbox(.inbox).id) {}
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    /// A launch with the database from last time: the cursor was issued by another server instance.
    @Test(arguments: modes) func foreignCursorRebuilds(mode: ContainerKind) async throws {
        let first = try await Harness(mode)
        try await first.engine.refresh()
        let id = try await first.row("Message 2").id
        let second = try await Harness(mode, data: dataset(4), store: first.store)
        try await second.engine.refresh()
        #expect(try await second.subjects() == ["Message 4", "Message 3", "Message 2", "Message 1"])
        #expect(try await second.row("Message 2").id == id)
        // An unintelligible cursor is the same thing.
        try await second.store.setCursor(SyncCursor(rawValue: Data("junk".utf8)),
                                         of: mode == .labels ? .account : .mailbox(second.mailbox(.inbox).id), account: second.account)
        try await second.backend.deliver(subject: "New")
        try await second.engine.refresh()
        try await second.expectConverged()
    }

    @Test(arguments: modes) func eventsDriveSync(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.start()
        try await eventually { h.engine.status.lastSyncedAt != nil }
        try await h.backend.deliver(subject: "Pushed")
        try await eventually { try await h.subjects().first == "Pushed" }
        try await eventually { try await h.mailbox(.inbox).unreadCount == 4 }
        try await h.backend.addMailbox(path: "Fresh")
        try await eventually { try await h.store.mailboxes(of: h.account).fetch().contains { $0.name == "Fresh" } }
        await h.engine.stop()
        try await eventually { h.backend.eventListenerCount == 0 }
        // After stopping, the engine is silent.
        try await h.backend.deliver(subject: "Late")
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await h.subjects().first == "Pushed")
    }

    @Test(arguments: modes) func mailboxesComeAndGo(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let work = try await h.mailbox(named: "Work")
        try await h.engine.open(work.id)
        let renamed = try await h.backend.renameMailbox(#require(await h.backend.mailboxID(forPath: "Work")), to: "Jobs")
        try await h.engine.refresh()
        let names = try await h.store.mailboxes(of: h.account).fetch().map(\.name)
        #expect(names.contains("Jobs") && !names.contains("Work"))
        let jobs = try await h.mailbox(named: "Jobs")
        try await h.engine.open(jobs.id)
        #expect(try await h.store.messages(in: jobs.id, limit: 10).fetch().map(\.subject) == ["Filed"])
        try await h.backend.removeMailbox(renamed)
        try await h.engine.refresh()
        #expect(try await !h.store.mailboxes(of: h.account).fetch().map(\.name).contains("Jobs"))
        try await h.expectConverged()
    }

    @Test(arguments: modes) func concurrentRefreshesCoalesce(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        await h.backend.resetCallCounts()
        await h.backend.setDelay(.milliseconds(20))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { try await h.engine.refresh() } }
            try await group.waitForAll()
        }
        // One running pass and one pending. (One more is possible if a request managed to arrive between them.)
        #expect(await h.backend.callCount(.listMailboxes) <= 3)
    }

    @Test(arguments: modes) func retriesByItself(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        await h.backend.setPersistentFailure(.offline)
        try await h.engine.start()
        try await eventually { h.engine.status.connection == .offline && h.engine.status.lastError != nil }
        await h.backend.clearFailures()
        try await eventually { try await h.store.mailboxes(of: h.account).fetch().isEmpty == false }
        try await eventually { h.engine.status.connection == .online && h.engine.status.lastError == nil }
        #expect(try await h.list().count == 6)
        await h.engine.stop()
    }

    @Test(arguments: modes) func honorsRetryAfter(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        await h.backend.injectFailure(.rateLimited(retryAfter: 0.2), for: .changes)
        let elapsed = try await ContinuousClock().measure { try await h.engine.refresh() }
        #expect(elapsed >= .milliseconds(200))
        #expect(try await h.list().count == 6)
        // A long pause is not waited out inside the call and is not violated by the following ones.
        let strict = try await Harness(mode, configure: { $0.maxInlineWait = .milliseconds(10) })
        await strict.backend.injectFailure(.rateLimited(retryAfter: 60), for: .listMailboxes)
        await #expect(throws: BackendError.self) { try await strict.engine.refresh() }
        #expect(strict.engine.status.connection == .rateLimited)
        await #expect(throws: BackendError.self) { try await strict.engine.refresh() }
        #expect(await strict.backend.callCount(.listMailboxes) == 1)
    }

    @Test(arguments: modes) func authenticationRequiredStopsRetries(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.start()
        try await eventually { h.engine.status.lastSyncedAt != nil }
        let updates = h.engine.statusUpdates()
        let seen = Task { () -> Bool in
            for await status in updates where status.connection == .authenticationRequired { return true }
            return false
        }
        await h.backend.setPersistentFailure(.authenticationRequired)
        try await h.engine.perform(.setRead([h.row("Message 5").id], true))
        #expect(await seen.value)
        try await Task.sleep(for: .milliseconds(150))
        var calls = 0
        for operation in FakeOperation.allCases { calls += await h.backend.callCount(operation) }
        try await Task.sleep(for: .milliseconds(300))
        var later = 0
        for operation in FakeOperation.allCases { later += await h.backend.callCount(operation) }
        #expect(calls == later)
        // The action is neither lost nor cancelled; after signing in everything continues.
        #expect(try await h.row("Message 5").isRead)
        await h.backend.clearFailures()
        try await h.engine.refresh()
        try await eventually { try await h.remoteHeader("Message 5").isRead }
        #expect(h.engine.status.connection == .online)
        await h.engine.stop()
    }

    @Test(arguments: modes) func threads(mode: ContainerKind) async throws {
        let start = Date(timeIntervalSince1970: 1_700_100_000)
        let extra = [
            FakeMessage(key: 50, from: ann, to: [owner], subject: "Plan", text: "a", date: start),
            FakeMessage(key: 51, from: owner, to: [ann], subject: "Re: Plan", text: "b", date: start.addingTimeInterval(60),
                        location: .role(.sent), replyTo: 50),
            FakeMessage(key: 52, from: ann, to: [owner], subject: "Re: Plan", text: "c", date: start.addingTimeInterval(120), replyTo: 51),
        ]
        let h = try await Harness(mode, data: dataset(extra: extra))
        try await h.engine.refresh()
        let root = try await h.row("Plan")
        #expect(root.threadMessageCount == 2)
        try await h.engine.open(h.mailbox(.sent).id)
        try await h.backend.deliver(subject: "Re: Plan", replyingTo: h.remote("Plan"))
        try await h.engine.refresh()
        let id = try #require(root.threadID)
        #expect(try await h.store.messages(inThread: id).fetch().map(\.subject) == ["Plan", "Re: Plan", "Re: Plan", "Re: Plan"])
        #expect(try await h.store.thread(id).fetch()?.messageCount == 4)
        #expect(try await h.row("Message 1").threadMessageCount == 1)
    }
}
