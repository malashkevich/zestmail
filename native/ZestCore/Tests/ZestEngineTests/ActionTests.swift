import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

@Suite struct Actions {
    @Test(arguments: modes) func applyLocallyThenReachServer(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let read = try await h.row("Message 5"), archived = try await h.row("Message 3"), trashed = try await h.row("Message 1")
        let moved = try await h.row("Message 2"), flagged = try await h.row("Message 6")
        let work = try await h.mailbox(named: "Work")

        try await h.engine.perform(.setRead([read.id], true))
        #expect(try await h.row("Message 5").isRead)
        #expect(try await h.mailbox(.inbox).unreadCount == 2)
        try await h.engine.perform(.setFlagged([flagged.id], true))
        #expect(try await h.row("Message 6").isFlagged)
        try await h.engine.perform(.archive([archived.id]))
        try await h.engine.perform(.trash([trashed.id]))
        try await h.engine.perform(.move([moved.id], to: work.id))
        // Everything is visible before a single request to the server.
        #expect(try await h.subjects() == ["Message 6", "Message 5", "Message 4"])
        #expect(try await h.mailbox(.inbox).unreadCount == 0)
        #expect(try await h.mailbox(.inbox).totalCount == 3)
        #expect(try await h.detail(trashed.id)?.mailboxIDs == [h.mailbox(.trash).id])
        #expect(try await h.detail(archived.id)?.mailboxIDs == [h.archive().id])
        #expect(try await h.mailbox(named: "Work").totalCount == 2)
        #expect(await h.backend.callCount(.apply) == 0)

        try await h.engine.sendPendingActions()
        try await h.engine.refresh()
        try await h.expectConverged()
        #expect(try await h.isOnServer("Message 1", in: .trash))
        #expect(try await !h.isOnServer("Message 3", in: .inbox))
        // The messages kept their identity although in folder mode their server id changed.
        #expect(try await h.detail(trashed.id)?.mailboxIDs == [h.mailbox(.trash).id])
        #expect(try await h.detail(archived.id)?.mailboxIDs == [h.archive().id])
        #expect(try await h.detail(moved.id)?.mailboxIDs.contains(work.id) == true)
        try await h.engine.loadBody(moved.id)
        #expect(try await h.detail(moved.id)?.body?.text?.contains("Text 2") == true)
    }

    @Test(arguments: modes) func labelsOnlyWhereSupported(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let id = try await h.row("Message 2").id, work = try await h.mailbox(named: "Work").id
        guard h.engine.capabilities.customLabels else {
            await #expect(throws: EngineError.labelsNotSupported) { try await h.engine.perform(.addLabel([id], work)) }
            return
        }
        try await h.engine.perform(.addLabel([id], work))
        #expect(try await h.detail(id)?.mailboxIDs.isSuperset(of: [work, h.mailbox(.inbox).id]) == true)
        try await h.engine.sendPendingActions()
        try await h.engine.perform(.removeLabel([id], work))
        try await h.engine.sendPendingActions()
        #expect(try await h.detail(id)?.mailboxIDs.contains(work) == false)
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    /// Several actions in a row on one message: moves change the server id, and the next action waits for the
    /// new one.
    @Test(arguments: modes) func chainOnOneMessageKeepsOrder(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.start()
        try await eventually { h.engine.status.lastSyncedAt != nil }
        let id = try await h.row("Message 3").id, inbox = try await h.mailbox(.inbox).id
        await h.backend.setDelay(.milliseconds(5))
        try await h.engine.perform(.archive([id]))
        try await Task.sleep(for: .milliseconds(8))
        try await h.engine.perform(.setRead([id], true))
        try await h.engine.perform(.move([id], to: inbox))
        try await Task.sleep(for: .milliseconds(8))
        try await h.engine.perform(.setFlagged([id], true))
        try await h.engine.perform(.trash([id]))
        #expect(try await h.detail(id)?.mailboxIDs == [h.mailbox(.trash).id])
        try await eventually { try await h.store.pendingActions(of: h.account).fetch().isEmpty }
        let server = try await h.remoteHeader("Message 3")
        #expect(server.isRead && server.isFlagged)
        #expect(server.mailboxes == [await h.backend.mailboxID(for: .trash)!])
        #expect(try await h.detail(id)?.mailboxIDs == [h.mailbox(.trash).id])
        #expect(try await h.store.failedActions(of: h.account).fetch().isEmpty)
        await h.engine.stop()
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    @Test(arguments: modes) func bulkActionIsOneRequest(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(30))
        try await h.engine.refresh()
        let ids = try await h.list().map(\.id)
        try await h.engine.perform(.archive(ids))
        #expect(try await h.list().isEmpty)
        try await h.engine.sendPendingActions()
        #expect(await h.backend.callCount(.apply) == 1)
        try await h.engine.refresh()
        try await h.expectConverged()
        for id in ids { #expect(try await h.detail(id)?.mailboxIDs == [h.archive().id]) }
    }

    @Test(arguments: modes) func offlineQueueSurvivesRestart(mode: ContainerKind) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = FakeBackend(mode: mode, dataset: dataset())
        var archivedID: MessageID!
        do {
            let h = try await Harness(mode, store: try Store.open(directory: directory), backend: backend)
            try await h.engine.start()
            try await eventually { h.engine.status.lastSyncedAt != nil }
            await backend.setPersistentFailure(.offline)
            archivedID = try await h.row("Message 3").id
            try await h.engine.perform(.setRead([h.row("Message 1").id], true))
            try await h.engine.perform(.archive([archivedID]))
            try await h.engine.perform(.setFlagged([archivedID], true))
            try await eventually { h.engine.status.connection == .offline }
            await h.engine.stop()
        }
        #expect(await backend.appliedMutations().isEmpty)
        await backend.clearFailures()

        let h = try await Harness(mode, store: try Store.open(directory: directory), backend: backend)
        // Still before the network: the database remembers both the actions and their result.
        let restored = try await h.store.pendingActions(of: h.account).fetch()
        let refused = try await h.store.failedActions(of: h.account).fetch()
        #expect(restored.count == 3, "\(restored) | failed: \(refused)")
        #expect(try await h.row("Message 1").isRead)
        #expect(try await !h.subjects().contains("Message 3"))
        try await h.engine.start()
        try await eventually { try await h.store.pendingActions(of: h.account).fetch().isEmpty }
        #expect(try await h.remoteHeader("Message 1").isRead)
        #expect(try await h.remoteHeader("Message 3").isFlagged)
        #expect(try await !h.isOnServer("Message 3", in: .inbox))
        #expect(try await h.detail(archivedID)?.mailboxIDs.contains(h.archive().id) == true)
        await h.engine.stop()
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    /// An action made right before stopping is not sent after it: another engine may already have opened the
    /// database.
    @Test(arguments: modes) func nothingIsSentAfterStop(mode: ContainerKind) async throws {
        for _ in 0..<30 {
            let h = try await Harness(mode)
            try await h.engine.start()
            try await eventually { h.engine.status.lastSyncedAt != nil }
            try await h.engine.perform(.setRead([h.row("Message 1").id], true))
            try await h.engine.perform(.setFlagged([h.row("Message 2").id], true))
            await h.engine.stop()
            func calls() async -> Int {
                var sum = 0
                for operation in FakeOperation.allCases { sum += await h.backend.callCount(operation) }
                return sum
            }
            let before = await calls()
            try await Task.sleep(for: .milliseconds(15))
            #expect(await calls() == before)
        }
    }

    @Test(arguments: modes) func connectivityReturns(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.start()
        try await eventually { h.engine.status.lastSyncedAt != nil }
        await h.backend.setPersistentFailure(.offline)
        try await h.engine.perform(.trash([h.row("Message 2").id]))
        try await eventually { h.engine.status.connection == .offline }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await !h.subjects().contains("Message 2"))
        #expect(try await h.store.failedActions(of: h.account).fetch().isEmpty)
        await h.backend.clearFailures()
        try await eventually { try await h.isOnServer("Message 2", in: .trash) }
        await h.engine.stop()
    }

    /// The server performed the action but the response was lost: a repeat breaks nothing.
    @Test(arguments: modes) func lostReplyIsRetried(mode: ContainerKind) async throws {
        for error in [BackendError.offline, .server(status: 0, message: ""), .server(status: 503, message: "")] {
            let h = try await Harness(mode)
            try await h.engine.start()
            try await eventually { h.engine.status.lastSyncedAt != nil }
            let id = try await h.row("Message 3").id
            await h.backend.injectFailure(error, for: .apply, phase: .afterEffect)
            try await h.engine.perform(.archive([id]))
            try await eventually { try await h.store.pendingActions(of: h.account).fetch().isEmpty }
            #expect(try await h.detail(id)?.mailboxIDs == [h.archive().id])
            #expect(try await h.store.failedActions(of: h.account).fetch().isEmpty)
            await h.engine.stop()
            try await h.engine.refresh()
            try await h.expectConverged()
        }
    }

    @Test(arguments: modes) func permanentFailureRollsBack(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let before = try await h.list(), counts = try await h.mailbox(.inbox)
        let target = try await h.row("Message 3")
        // A refusal both for the batch and for a single message.
        await h.backend.injectFailure(.server(status: 400, message: "Not allowed"), for: .apply)
        try await h.engine.perform(.archive([target.id]))
        #expect(try await h.list().count == 5)
        try await h.engine.sendPendingActions()
        #expect(try await h.list() == before)
        #expect(try await h.mailbox(.inbox) == counts)
        let failed = try #require(try await h.store.failedActions(of: h.account).fetch().first)
        #expect(failed.messageID == target.id && failed.action == .archive && failed.messageSubject == "Message 3")
        #expect(failed.failure?.code == .rejected && failed.failure?.message.contains("Not allowed") == true)
        #expect(try await h.store.pendingActions(of: h.account).fetch().isEmpty)

        try await h.engine.retryFailedAction(failed.id)
        try await h.engine.sendPendingActions()
        #expect(try await h.store.failedActions(of: h.account).fetch().isEmpty)
        #expect(try await !h.isOnServer("Message 3", in: .inbox))
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    @Test(arguments: modes) func failureRollsBackOnlyItself(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let id = try await h.row("Message 3").id
        try await h.engine.perform(.setRead([id], true))
        try await h.engine.perform(.setFlagged([id], true))
        await h.backend.injectFailure(.server(status: 403, message: ""), for: .apply)
        try await h.engine.sendPendingActions()
        let row = try await h.row("Message 3")
        #expect(!row.isRead && row.isFlagged)
        #expect(try await h.remoteHeader("Message 3").isFlagged)
    }

    @Test(arguments: modes) func oneBadMessageDoesNotSpoilTheBatch(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let ids = try await h.list().map(\.id)
        // A refusal for the whole batch, then for the first message of it.
        await h.backend.injectFailure(.server(status: 400, message: ""), for: .apply, count: 2)
        try await h.engine.perform(.setFlagged(ids, true))
        try await h.engine.sendPendingActions()
        #expect(try await h.store.failedActions(of: h.account).fetch().count == 1)
        #expect(try await h.list().filter(\.isFlagged).count == 5)
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    @Test(arguments: modes) func persistentServerErrorsEventuallyFail(mode: ContainerKind) async throws {
        let h = try await Harness(mode, configure: { $0.maxActionAttempts = 3; $0.retryBaseDelay = .milliseconds(5) })
        try await h.engine.start()
        try await eventually { h.engine.status.lastSyncedAt != nil }
        await h.backend.setPersistentFailure(.server(status: 500, message: "Oops"), for: [.apply])
        try await h.engine.perform(.setRead([h.row("Message 1").id], true))
        try await eventually { try await h.store.failedActions(of: h.account).fetch().count == 1 }
        #expect(await h.backend.callCount(.apply) == 3)
        #expect(try await !h.row("Message 1").isRead)
        await h.engine.stop()
    }

    @Test(arguments: modes) func oppositeActionsCollapse(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let id = try await h.row("Message 1").id, inbox = try await h.mailbox(.inbox)
        try await h.engine.perform(.setRead([id], true))
        try await h.engine.perform(.setRead([id], false))
        try await h.engine.perform(.setFlagged([id], true))
        try await h.engine.perform(.setFlagged([id], false))
        try await h.engine.perform(.archive([id]))
        try await h.engine.perform(.move([id], to: inbox.id))
        #expect(try await h.store.pendingActions(of: h.account).fetch().isEmpty)
        #expect(try await h.mailbox(.inbox) == inbox)
        // The last action has the last word; unnecessary requests are not sent.
        try await h.engine.perform(.archive([id]))
        try await h.engine.perform(.trash([id]))
        try await h.engine.perform(.setRead([id], true))
        try await h.engine.perform(.setRead([id], true))
        #expect(try await h.store.pendingActions(of: h.account).fetch().map(\.action) == [.trash, .setRead(true)])
        try await h.engine.sendPendingActions()
        #expect(await h.backend.callCount(.apply) == 2)
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    @Test(arguments: modes) func unavailableActionsAreRefused(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let row = try await h.row("Message 1")
        await #expect(throws: EngineError.invalidTarget) {
            try await h.engine.perform(.move([row.id], to: MailboxID(rawValue: 999)))
        }
        // A server without an archive and Trash.
        let roles: Set<MailboxRole> = mode == .folders ? [.archive, .trash] : [.trash]
        let left = await h.backend.currentMailboxes().filter { !roles.contains($0.role ?? .all) || $0.role == nil }
        try await h.store.replaceMailboxes(left, account: h.account, updateCounts: true)
        await #expect(throws: EngineError.noMailbox(.trash)) { try await h.engine.perform(.trash([row.id])) }
        if mode == .folders {
            await #expect(throws: EngineError.noMailbox(.archive)) { try await h.engine.perform(.archive([row.id])) }
        }
        #expect(try await h.row("Message 1") == row)
    }
}

@Suite struct Races {
    /// The batch of changes was assembled before the action but is applied when the action is already waiting,
    /// sent or confirmed.
    @Test(arguments: modes, [false, true]) func staleChangesDoNotUndoAction(mode: ContainerKind, confirmed: Bool) async throws {
        let backend = FakeBackend(mode: mode, dataset: dataset())
        let holding = HoldingBackend(backend)
        let h = try await Harness(mode, backend: backend, wrapping: { _ in holding })
        try await h.engine.refresh()
        let read = try await h.row("Message 5").id, archived = try await h.row("Message 3").id

        // A flag changes on the server, so the batch contains both messages, unread and in Inbox.
        try await backend.remoteSetFlagged(h.remote("Message 5"), true)
        try await backend.remoteSetFlagged(h.remote("Message 3"), true)
        await holding.hold(.changes)
        let sync = Task { try await h.engine.refresh() }
        try await eventually { await holding.isHolding(.changes) }

        // Observe the whole interval: the message must not flicker even once.
        let inbox = try await h.mailbox(.inbox).id
        try await h.engine.perform(.setRead([read], true))
        try await h.engine.perform(.archive([archived]))
        let flicker = Task { () -> Bool in
            for try await rows in h.store.messages(in: inbox, limit: 100).values {
                if rows.contains(where: { ($0.id == read && !$0.isRead) || $0.subject == "Message 3" }) { return true }
            }
            return false
        }
        var sending: Task<Void, any Error>?
        if confirmed {
            sending = Task { try await h.engine.sendPendingActions() }
            try await eventually {
                try await h.store.pendingActions(of: h.account).fetch().allSatisfy { $0.state == .confirmed }
            }
        }
        await holding.release(.changes)
        try await sync.value
        try await sending?.value
        #expect(try await h.row("Message 5").isRead)
        #expect(try await h.row("Message 5").isFlagged)
        #expect(try await !h.subjects().contains("Message 3"))
        #expect(try await h.mailbox(.inbox).unreadCount == 1)
        #expect(try await h.mailbox(.inbox).totalCount == 5)

        try await h.engine.sendPendingActions()
        try await h.engine.refresh()
        try await h.expectConverged()
        try await Task.sleep(for: .milliseconds(50))
        flicker.cancel()
        #expect(try await flicker.value == false)
    }

    /// The page was requested before the action but arrived when everything was already confirmed and
    /// synchronized.
    @Test(arguments: modes) func stalePageDoesNotUndoAction(mode: ContainerKind) async throws {
        let backend = FakeBackend(mode: mode, dataset: dataset())
        let holding = HoldingBackend(backend)
        let h = try await Harness(mode, backend: backend, wrapping: { _ in holding }, configure: { $0.pageSize = 3 })
        try await h.engine.refresh()
        let inbox = try await h.mailbox(.inbox).id
        await holding.hold(.page)
        let paging = Task { try await h.engine.loadMore(inbox) }
        try await eventually { await holding.isHolding(.page) }
        // We learn about the messages of the page from the changes and act at once.
        try await backend.remoteSetFlagged(h.remote("Message 1"), true)
        try await backend.remoteSetFlagged(h.remote("Message 3"), true)
        try await backend.remoteDelete(h.remote("Message 2"))
        try await h.engine.refresh()
        let read = try await h.known("Message 1"), archived = try await h.known("Message 3")
        try await h.engine.perform(.setRead([read], true))
        try await h.engine.perform(.archive([archived]))
        try await h.engine.sendPendingActions()
        try await h.engine.refresh()
        await holding.release(.page)
        _ = try await paging.value
        #expect(try await h.subjects() == ["Message 6", "Message 5", "Message 4", "Message 1"])
        #expect(try await h.row("Message 1").isRead)
        #expect(try await h.row("Message 1").isFlagged)
        try await h.expectConverged()
    }

    /// The server has already performed the action and reported it through synchronization, while the response
    /// to the action itself is still on its way.
    @Test(arguments: modes) func syncOvertakesReply(mode: ContainerKind) async throws {
        let backend = FakeBackend(mode: mode, dataset: dataset())
        let holding = HoldingBackend(backend)
        let h = try await Harness(mode, backend: backend, wrapping: { _ in holding })
        try await h.engine.refresh()
        let id = try await h.row("Message 3").id
        await holding.hold(.apply)
        try await h.engine.perform(.archive([id]))
        let sending = Task { try await h.engine.sendPendingActions() }
        try await eventually { await holding.isHolding(.apply) }
        try await h.engine.refresh()
        #expect(try await h.detail(id)?.mailboxIDs == [h.archive().id])
        await holding.release(.apply)
        try await sending.value
        #expect(try await h.detail(id)?.mailboxIDs == [h.archive().id])
        try await h.engine.refresh()
        try await h.expectConverged()
        #expect(try await h.detail(id) != nil)
    }

    /// While the action waits for the network, another client changes the same message: the foreign change is
    /// visible, our own stays on top.
    @Test(arguments: modes) func remoteChangeMergesUnderPendingAction(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let id = try await h.row("Message 1").id
        await h.backend.setPersistentFailure(.offline, for: [.apply])
        try await h.engine.perform(.setRead([id], true))
        try await h.backend.remoteSetFlagged(h.remote("Message 1"), true)
        try await h.engine.refresh()
        let row = try await h.row("Message 1")
        #expect(row.isRead && row.isFlagged)
        #expect(try await h.mailbox(.inbox).unreadCount == 2)
        // The message was deleted on the server: there is nothing more to wait for.
        try await h.backend.remoteDelete(h.remote("Message 1"))
        try await h.engine.refresh()
        try await h.engine.refresh()
        #expect(try await !h.subjects().contains("Message 1"))
        #expect(try await h.store.pendingActions(of: h.account).fetch().isEmpty)
        await h.backend.clearFailures()
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    /// The action waits for the network, and meanwhile the message has moved (in folder mode, its id has
    /// changed).
    @Test(arguments: modes) func pendingActionFollowsMovedMessage(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let work = try await h.mailbox(named: "Work")
        try await h.engine.open(work.id)
        let id = try await h.row("Message 1").id
        await h.backend.setPersistentFailure(.offline, for: [.apply])
        try await h.engine.perform(.setRead([id], true))
        try await h.backend.remoteMove(h.remote("Message 1"), to: #require(await h.backend.mailboxID(forPath: "Work")))
        try await h.engine.refresh()
        let moved = try #require(try await h.store.messages(in: work.id, limit: 10).fetch().first { $0.id == id })
        #expect(moved.isRead)
        await h.backend.clearFailures()
        try await h.engine.sendPendingActions()
        #expect(try await h.remoteHeader("Message 1").isRead)
        try await h.engine.refresh()
        try await h.expectConverged()
    }

    /// The same Message-ID on two live messages is not a move.
    @Test(arguments: modes) func copiesWithSameMessageIDStaySeparate(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        let workID = try #require(await h.backend.mailboxID(forPath: "Work"))
        try await h.backend.deliver(subject: "To myself", rfcMessageID: "same@x")
        try await h.engine.refresh()
        let work = try await h.mailbox(named: "Work")
        try await h.engine.open(work.id)
        try await h.backend.deliver(subject: "To myself", rfcMessageID: "same@x", to: workID)
        try await h.engine.refresh()
        try await h.engine.refresh()
        let original = try await h.row("To myself")
        let copy = try #require(try await h.store.messages(in: work.id, limit: 10).fetch().first { $0.subject == "To myself" })
        #expect(original.id != copy.id)
        // Archive one: the other is not affected, and neither is taken for the other.
        try await h.engine.perform(.archive([original.id]))
        try await h.engine.sendPendingActions()
        try await h.engine.refresh()
        #expect(try await h.detail(original.id)?.mailboxIDs == [h.archive().id])
        #expect(try await h.detail(copy.id)?.mailboxIDs.contains(work.id) == true)
        try await h.expectConverged()
    }

    /// In folder mode the ids of a whole folder changed: messages, bodies and actions stay in place.
    @Test func renumberedFolderKeepsLocalState() async throws {
        let h = try await Harness(.folders)
        try await h.engine.refresh()
        let before = try await h.list().map(\.id), id = try await h.row("Message 1").id
        try await h.engine.loadBody(id)
        await h.backend.setPersistentFailure(.offline, for: [.apply])
        try await h.engine.perform(.setRead([id], true))
        try await h.backend.renumberMailbox(#require(await h.backend.mailboxID(for: .inbox)))
        try await h.engine.refresh()
        #expect(try await h.list().map(\.id) == before)
        #expect(try await h.detail(id)?.bodyState == .loaded)
        await h.backend.clearFailures()
        try await h.engine.sendPendingActions()
        #expect(try await h.remoteHeader("Message 1").isRead)
        try await h.engine.refresh()
        try await h.expectConverged()
    }
}
