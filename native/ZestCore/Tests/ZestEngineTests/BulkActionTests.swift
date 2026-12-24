import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

/// One action on many messages: one step to undo, few requests.
@Suite struct BulkActionTests {
    private static let roles: [MailboxRole] = [.inbox, .trash]

    private func harness(_ mode: ContainerKind, _ count: Int = 8, configure: (inout EngineConfiguration) -> Void = { _ in }) async throws -> Harness {
        let h = try await Harness(mode, data: dataset(count), configure: { $0.pageSize = 1000; configure(&$0) })
        try await h.engine.refresh()
        for role in Self.roles { try await h.engine.open(h.mailbox(role).id) }
        #expect(try await h.list().count == count)
        await h.backend.resetCallCounts()
        return h
    }

    private func settle(_ h: Harness, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await h.engine.sendPendingActions()
        try await h.engine.refresh()
        try await h.expectConverged(Self.roles, sourceLocation: sourceLocation)
        #expect(try await h.store.failedActions(of: h.account).fetch().isEmpty, sourceLocation: sourceLocation)
    }

    /// Two flagged, half unread.
    private func mixed(_ mode: ContainerKind) async throws -> (Harness, [MessageRow]) {
        let h = try await harness(mode)
        try await h.engine.perform(.setFlagged([h.row("Message 2").id, h.row("Message 3").id], true))
        try await settle(h)
        let before = try await h.list()
        #expect(Set(before.map(\.isRead)).count == 2 && Set(before.map(\.isFlagged)).count == 2)
        return (h, before)
    }

    // MARK: - Marks

    @Test(arguments: modes, [false, true]) func undoOfMarksRestoresEachMessage(mode: ContainerKind, sent: Bool) async throws {
        let (h, before) = try await mixed(mode)
        let ids = before.map(\.id)
        let read = try await h.engine.perform(.setRead(ids, true))
        #expect(Set(read.messages) == Set(before.filter { !$0.isRead }.map(\.id)))
        if sent { try await settle(h) }
        let flagged = try await h.engine.perform(.setFlagged(ids, true))
        if sent { try await settle(h) }
        #expect(try await h.list().allSatisfy { $0.isRead && $0.isFlagged })
        try await h.engine.undo(flagged)
        #expect(try await h.list().map(\.isFlagged) == before.map(\.isFlagged))
        #expect(try await h.list().allSatisfy(\.isRead))
        try await h.engine.undo(read)
        #expect(try await h.list() == before)
        try await settle(h)
        #expect(try await h.list() == before)
    }

    /// What the user has changed since then stays.
    @Test(arguments: modes) func undoOfMarksKeepsLaterChanges(mode: ContainerKind) async throws {
        let (h, before) = try await mixed(mode)
        let undo = try await h.engine.perform(.setRead(before.map(\.id), true))
        let one = try await h.row("Message 5").id, gone = try await h.row("Message 7").id
        try await h.engine.perform(.setRead([one], false))
        try await h.engine.perform(.trash([gone]))
        try await h.engine.undo(undo)
        #expect(try await h.list().map(\.isRead) == before.filter { $0.id != gone }.map(\.isRead))
        #expect(try await h.subjects(.trash).contains("Message 7"))
        try await settle(h)
    }

    // MARK: - Moves

    @Test(arguments: modes, [false, true]) func mixedSelectionMovesAndComesBack(mode: ContainerKind, sent: Bool) async throws {
        let (h, before) = try await mixed(mode)
        for intent in [MailIntent.archive(before.map(\.id)), .trash(before.map(\.id)), .move(before.map(\.id), to: try await h.mailbox(named: "Work").id)] {
            let undo = try await h.engine.perform(intent)
            #expect(undo.messages.count == before.count)
            #expect(try await h.list().isEmpty)
            if sent { try await settle(h) }
            try await h.engine.undo(undo)
            #expect(try await h.list() == before)
            try await settle(h)
            #expect(try await h.list() == before)
        }
    }

    @Test(arguments: modes) func offlineThenUndone(mode: ContainerKind) async throws {
        let (h, before) = try await mixed(mode)
        await h.backend.resetCallCounts()
        await h.backend.setPersistentFailure(.offline)
        let read = try await h.engine.perform(.setRead(before.map(\.id), true))
        let undo = try await h.engine.perform(.archive(before.map(\.id)))
        #expect(try await h.list().isEmpty)
        await #expect(throws: BackendError.offline) { try await h.engine.refresh() }
        try await h.engine.undo(undo)
        try await h.engine.undo(read)
        #expect(try await h.list() == before)
        await h.backend.clearFailures()
        try await settle(h)
        #expect(try await h.list() == before)
    }

    @Test(arguments: modes) func offlineThenSent(mode: ContainerKind) async throws {
        let (h, before) = try await mixed(mode)
        await h.backend.setPersistentFailure(.offline)
        try await h.engine.perform(.archive(before.map(\.id)))
        #expect(try await h.store.pendingActionCount(of: h.account).fetch() == before.count)
        await #expect(throws: BackendError.offline) { try await h.engine.sendPendingActions() }
        await h.backend.clearFailures()
        try await settle(h)
        #expect(try await h.list().isEmpty)
        #expect(try await h.store.pendingActionCount(of: h.account).fetch() == 0)
    }

    // MARK: - Size

    @Test(arguments: modes) func largeBatchIsAFewRequests(mode: ContainerKind) async throws {
        let h = try await harness(mode, 900)
        let before = try await h.list(), ids = before.map(\.id)
        #expect(ids.count == 900)
        let clock = ContinuousClock()
        var undo: MailUndo?
        let time = try await clock.measure { undo = try await h.engine.perform(.trash(ids)) }
        #expect(time < .seconds(20))
        #expect(undo?.messages.count == ids.count)
        try await h.engine.sendPendingActions()
        #expect(await h.backend.callCount(.apply) == 2)
        try await h.engine.undo(#require(undo))
        #expect(try await h.list() == before)
        try await settle(h)
        #expect(try await h.list() == before)
    }

    /// One message the server refuses must not cost a request for each of the others.
    @Test(arguments: modes) func refusedBatchIsSplit(mode: ContainerKind) async throws {
        let h = try await harness(mode, 200)
        await h.backend.injectFailure(.server(status: 400, message: "No"), for: .apply)
        try await h.engine.perform(.setFlagged(h.list().map(\.id), true))
        try await h.engine.sendPendingActions()
        #expect(await h.backend.callCount(.apply) == 11)
        #expect(try await h.list().allSatisfy(\.isFlagged))
        try await settle(h)
    }

    // MARK: - Queries

    @Test(arguments: modes) func queriesForManyMessages(mode: ContainerKind) async throws {
        let (h, before) = try await mixed(mode)
        let inbox = try await h.mailbox(.inbox).id
        let keys = try await h.store.conversationKeys(in: inbox).fetch()
        #expect(Set(keys) == Set(before.map { row in row.threadID.map(ConversationKey.thread) ?? .message(row.id) }))
        let marks = try await h.store.messages(ofConversations: keys, in: inbox).fetch()
        #expect(marks.map(\.id) == before.map(\.id))
        #expect(marks.map(\.isFlagged) == before.map(\.isFlagged))
        let some = [before[3].id, before[0].id]
        #expect(try await h.store.marks(ofMessages: some).fetch().map(\.id) == some)
        #expect(try await h.store.messages(ofConversations: [.message(some[0])], in: inbox).fetch().map(\.id) == [some[0]])
        #expect(try await h.store.mailboxIDs(ofMessages: some).fetch()[some[0]]?.contains(inbox) == true)
        #expect(try await h.store.unreadMessageIDs(in: inbox).fetch() == before.filter { !$0.isRead }.map(\.id))
        #expect(try await h.store.messages(ofConversations: [], in: inbox).fetch().isEmpty)
    }
}
