import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

/// Junk, restoring, labels, permanent deletion, and taking actions back.
@Suite struct MailActions {
    /// Also messages in Junk, Trash and Sent.
    private static func data() -> FakeDataset {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return dataset(extra: [
            FakeMessage(key: 2001, from: ann, to: [owner], subject: "Prize", text: "Junk", date: date, location: .role(.junk)),
            FakeMessage(key: 2002, from: ann, to: [owner], subject: "Old bill", text: "Trash", date: date, location: .role(.trash)),
            FakeMessage(key: 2003, from: ann, to: [owner], subject: "Old offer", text: "Trash", date: date.addingTimeInterval(5),
                        location: .role(.trash)),
            FakeMessage(key: 2004, from: owner, to: [ann], subject: "My reply", text: "Sent", date: date, location: .role(.sent)),
        ])
    }

    /// Everything the tests move messages between is loaded.
    private static let roles: [MailboxRole] = [.inbox, .junk, .trash, .sent]

    private func harness(_ mode: ContainerKind, wrapping wrap: (FakeBackend) -> any MailBackend = { $0 }) async throws -> Harness {
        let h = try await Harness(mode, data: Self.data(), wrapping: wrap)
        try await h.engine.refresh()
        for role in Self.roles { try await h.engine.open(h.mailbox(role).id) }
        return h
    }

    private func places(_ h: Harness, _ id: MessageID) async throws -> Set<MailboxID> {
        Set(try #require(try await h.detail(id)).mailboxIDs)
    }

    private func settle(_ h: Harness, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await h.engine.sendPendingActions()
        try await h.engine.refresh()
        try await h.expectConverged(Self.roles, sourceLocation: sourceLocation)
        #expect(try await h.store.failedActions(of: h.account).fetch().isEmpty, sourceLocation: sourceLocation)
    }

    // MARK: - Junk and Inbox

    @Test(arguments: modes) func junkAndNotJunk(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let id = try await h.row("Message 3").id, prize = try await h.row("Prize", in: .junk).id
        try await h.engine.perform(.markJunk([id]))
        try await h.engine.perform(.moveToInbox([prize]))
        #expect(try await places(h, id) == [h.mailbox(.junk).id])
        #expect(try await h.subjects().contains("Prize"))
        #expect(try await !h.subjects().contains("Message 3"))
        try await settle(h)
        #expect(try await h.isOnServer("Message 3", in: .junk))
        #expect(try await !h.isOnServer("Message 3", in: .inbox))
        #expect(try await h.isOnServer("Prize", in: .inbox))
        #expect(try await !h.isOnServer("Prize", in: .junk))
        // The same rows, although with folders the server ids are new.
        #expect(try await h.row("Message 3", in: .junk).id == id)
        #expect(try await h.row("Prize").id == prize)
    }

    @Test(arguments: modes) func restoreFromTrash(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let bill = try await h.row("Old bill", in: .trash).id
        try await h.engine.perform(.moveToInbox([bill]))
        #expect(try await h.subjects().contains("Old bill"))
        #expect(try await !h.subjects(.trash).contains("Old bill"))
        try await settle(h)
        #expect(try await h.isOnServer("Old bill", in: .inbox))
        #expect(try await !h.isOnServer("Old bill", in: .trash))
    }

    @Test func junkNeedsAFolder() async throws {
        let h = try await harness(.folders)
        let id = try await h.row("Message 3").id, before = try await h.subjects()
        let junk = try await h.mailbox(.junk).id
        let mailboxes = await h.backend.currentMailboxes().filter { $0.role != .junk }
        try await h.store.replaceMailboxes(mailboxes, account: h.account, updateCounts: false)
        await #expect(throws: EngineError.noMailbox(.junk)) { try await h.engine.perform(.markJunk([id])) }
        await #expect(throws: EngineError.invalidTarget) { try await h.engine.perform(.move([id], to: junk)) }
        #expect(try await h.subjects() == before)
    }

    // MARK: - Labels

    @Test(arguments: modes) func labelsOfAConversation(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let ids = [try await h.row("Message 2").id, try await h.row("Message 3").id]
        let work = try await h.mailbox(named: "Work").id, inbox = try await h.mailbox(.inbox).id
        guard h.engine.capabilities.customLabels else {
            await #expect(throws: EngineError.labelsNotSupported) {
                try await h.engine.perform(.changeLabels(ids, add: [work], remove: []))
            }
            return
        }
        let added = try await h.engine.perform(.changeLabels(ids, add: [work], remove: []))
        for id in ids { #expect(try await places(h, id).isSuperset(of: [work, inbox])) }
        try await h.engine.sendPendingActions()
        #expect(await h.backend.callCount(.apply) == 1)
        try await settle(h)
        try await h.engine.undo(added)
        for id in ids { #expect(try await !places(h, id).contains(work)) }
        try await settle(h)
        // Only the user's labels: the rest are places and computed containers.
        await #expect(throws: EngineError.invalidTarget) {
            try await h.engine.perform(.changeLabels(ids, add: [inbox], remove: []))
        }
    }

    /// A move out of a label's list takes the label off; the plain one only files the message under one more.
    @Test(arguments: modes) func moveOutOfALabel(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let work = try await h.mailbox(named: "Work").id, inbox = try await h.mailbox(.inbox).id
        try await h.engine.open(work)
        let id = try await h.known("Filed"), before = try await places(h, id)
        let undo = try await h.engine.perform(.move([id], to: inbox, from: work))
        #expect(try await places(h, id).contains(inbox))
        #expect(try await !places(h, id).contains(work))
        try await settle(h)
        #expect(try await h.isOnServer("Filed", in: .inbox))
        #expect(try await !places(h, id).contains(work))
        try await h.engine.undo(undo)
        try await settle(h)
        #expect(try await places(h, id) == before)
    }

    // MARK: - Undo

    enum Kind: CaseIterable { case archive, trash, junk, move, restore, notJunk, labels }

    private func start(_ kind: Kind, _ h: Harness) async throws -> (MessageID, MailIntent)? {
        let inInbox = try await h.row("Message 3").id, work = try await h.mailbox(named: "Work").id
        switch kind {
        case .archive: return (inInbox, .archive([inInbox]))
        case .trash: return (inInbox, .trash([inInbox]))
        case .junk: return (inInbox, .markJunk([inInbox]))
        case .move: return (inInbox, .move([inInbox], to: work))
        case .restore:
            let id = try await h.row("Old bill", in: .trash).id
            return (id, .moveToInbox([id]))
        case .notJunk:
            let id = try await h.row("Prize", in: .junk).id
            return (id, .moveToInbox([id]))
        case .labels:
            guard h.engine.capabilities.customLabels else { return nil }
            return (inInbox, .changeLabels([inInbox], add: [work], remove: []))
        }
    }

    /// The action never left the Mac: neither it nor its undo reaches the server.
    @Test(arguments: modes, Kind.allCases) func undoBeforeSending(mode: ContainerKind, kind: Kind) async throws {
        let h = try await harness(mode)
        guard let (id, intent) = try await start(kind, h) else { return }
        let before = try await places(h, id), counts = try await h.store.mailboxes(of: h.account).fetch()
        let undo = try await h.engine.perform(intent)
        #expect(undo.messages == [id])
        #expect(try await places(h, id) != before)
        try await h.engine.undo(undo)
        #expect(try await places(h, id) == before)
        #expect(try await h.store.mailboxes(of: h.account).fetch() == counts)
        #expect(try await h.store.pendingActions(of: h.account).fetch().isEmpty)
        try await h.engine.sendPendingActions()
        #expect(await h.backend.callCount(.apply) == 0)
        try await settle(h)
        #expect(try await places(h, id) == before)
    }

    /// The server has performed the action, and it is already synchronized.
    @Test(arguments: modes, Kind.allCases) func undoAfterSending(mode: ContainerKind, kind: Kind) async throws {
        let h = try await harness(mode)
        guard let (id, intent) = try await start(kind, h) else { return }
        let before = try await places(h, id), counts = try await h.store.mailboxes(of: h.account).fetch()
        let undo = try await h.engine.perform(intent)
        try await settle(h)
        #expect(await h.backend.callCount(.apply) == 1)
        try await h.engine.undo(undo)
        #expect(try await places(h, id) == before)
        #expect(try await h.store.mailboxes(of: h.account).fetch() == counts)
        try await settle(h)
        #expect(await h.backend.callCount(.apply) == 2)
        #expect(try await places(h, id) == before)
        // There is nothing left to take back.
        try await h.engine.undo(undo)
        #expect(try await h.store.pendingActions(of: h.account).fetch().isEmpty)
    }

    /// The request is on its way: its outcome is unknown, so the opposite action follows it.
    @Test(arguments: modes, Kind.allCases) func undoWhileSending(mode: ContainerKind, kind: Kind) async throws {
        var holding: HoldingBackend!
        let h = try await harness(mode) { base in
            holding = HoldingBackend(base)
            return holding
        }
        guard let (id, intent) = try await start(kind, h) else { return }
        let backend: HoldingBackend = holding, before = try await places(h, id)
        await backend.hold(.apply)
        let undo = try await h.engine.perform(intent)
        async let sending: Void = h.engine.sendPendingActions()
        try await eventually { await backend.isHolding(.apply) }
        try await h.engine.undo(undo)
        #expect(try await places(h, id) == before)
        await backend.release(.apply)
        try await sending
        #expect(try await places(h, id) == before)
        try await settle(h)
        #expect(try await places(h, id) == before)
    }

    /// Without a network both wait in the queue; the connection returns and the server ends up as it was.
    @Test(arguments: modes, Kind.allCases) func undoOffline(mode: ContainerKind, kind: Kind) async throws {
        let h = try await harness(mode)
        guard let (id, intent) = try await start(kind, h) else { return }
        let before = try await places(h, id)
        try await h.engine.start()
        await h.backend.setPersistentFailure(.offline)
        let undo = try await h.engine.perform(intent)
        try await eventually { h.engine.status.connection == .offline }
        #expect(try await places(h, id) != before)
        try await h.engine.undo(undo)
        #expect(try await places(h, id) == before)
        await h.backend.clearFailures()
        try await eventually { try await h.store.pendingActions(of: h.account).fetch().isEmpty }
        await h.engine.stop()
        try await settle(h)
        #expect(try await places(h, id) == before)
    }

    /// New actions wait for the network and survive a restart like the old ones.
    @Test(arguments: modes, Kind.allCases) func queuedOffline(mode: ContainerKind, kind: Kind) async throws {
        let h = try await harness(mode)
        guard let (id, intent) = try await start(kind, h) else { return }
        await h.backend.setPersistentFailure(.offline)
        try await h.engine.perform(intent)
        let expected = try await places(h, id)
        await #expect(throws: BackendError.offline) { try await h.engine.sendPendingActions() }
        #expect(try await places(h, id) == expected)
        await h.backend.clearFailures()
        let second = try await Harness(mode, store: h.store, backend: h.backend)
        try await settle(second)
        #expect(try await places(h, id) == expected)
    }

    @Test(arguments: modes) func undoKeepsLaterChanges(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let id = try await h.row("Message 3").id, before = try await places(h, id)
        let undo = try await h.engine.perform(.archive([id]))
        try await h.engine.perform(.setRead([id], true))
        try await h.engine.perform(.setFlagged([id], true))
        var expected = before
        if h.engine.capabilities.customLabels {
            let work = try await h.mailbox(named: "Work").id
            try await h.engine.perform(.changeLabels([id], add: [work], remove: []))
            expected.formUnion([work, try await h.mailbox(.flagged).id])
        }
        try await h.engine.undo(undo)
        #expect(try await places(h, id) == expected)
        #expect(try await h.row("Message 3").isRead)
        #expect(try await h.row("Message 3").isFlagged)
        try await settle(h)
        #expect(try await places(h, id) == expected)
        #expect(try await h.remoteHeader("Message 3").isRead)
        #expect(try await h.remoteHeader("Message 3").isFlagged)
    }

    /// A conversation is in several places at once, and every message returns to its own.
    @Test(arguments: modes) func undoReturnsEachMessageToItsPlace(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let received = try await h.row("Message 3").id, sent = try await h.row("My reply", in: .sent).id
        try await h.engine.open(h.archive().id)
        let filed = try await h.known("Archived")
        let ids = [received, sent, filed]
        var before: [Set<MailboxID>] = []
        for id in ids { before.append(try await places(h, id)) }
        let undo = try await h.engine.perform(.trash(ids))
        #expect(Set(undo.messages) == Set(ids))
        try await settle(h)
        try await h.engine.undo(undo)
        for (id, place) in zip(ids, before) { #expect(try await places(h, id) == place) }
        try await settle(h)
        for (id, place) in zip(ids, before) { #expect(try await places(h, id) == place) }
        #expect(try await h.isOnServer("My reply", in: .sent))
        #expect(try await !h.isOnServer("My reply", in: .trash))
    }

    @Test(arguments: modes) func marksHaveNothingToUndo(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let id = try await h.row("Message 3").id
        #expect(try await h.engine.perform(.setRead([id], true)).isEmpty)
        #expect(try await h.engine.perform(.setFlagged([id], true)).isEmpty)
        #expect(try await h.engine.perform(.moveToInbox([id])).isEmpty)
    }

    /// The server refused the action, so it has already been taken back.
    @Test(arguments: modes) func undoOfARefusedAction(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let id = try await h.row("Message 3").id, before = try await places(h, id)
        await h.backend.injectFailure(.server(status: 400, message: "No"), for: .apply)
        let undo = try await h.engine.perform(.trash([id]))
        try await h.engine.sendPendingActions()
        #expect(try await places(h, id) == before)
        try await h.engine.undo(undo)
        #expect(try await places(h, id) == before)
        #expect(try await h.store.pendingActions(of: h.account).fetch().isEmpty)
    }

    // MARK: - Permanent deletion

    @Test(arguments: modes) func deletePermanently(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let bill = try await h.row("Old bill", in: .trash).id, kept = try await h.row("Message 3").id
        let total = try await h.mailbox(.trash).totalCount
        // A message outside Trash and Junk is left alone.
        let undo = try await h.engine.perform(.deletePermanently([bill, kept]))
        #expect(undo.isEmpty)
        #expect(try await h.subjects(.trash) == ["Old offer"])
        #expect(try await h.subjects().contains("Message 3"))
        #expect(try await h.mailbox(.trash).totalCount == total - 1)
        // Nothing else can be done to it, and a stale answer does not show it again.
        try await h.engine.perform(.moveToInbox([bill]))
        #expect(try await !h.subjects().contains("Old bill"))
        #expect(await h.backend.callCount(.apply) == 0)
        try await settle(h)
        #expect(await h.backend.headersByMailbox().values.joined().allSatisfy { $0.subject != "Old bill" })
        #expect(try await h.detail(bill) == nil)
        #expect(try await h.detail(kept) != nil)
    }

    @Test(arguments: modes) func deletionWaitsForTheNetwork(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let id = try await h.row("Message 3").id
        await h.backend.setPersistentFailure(.offline)
        try await h.engine.perform(.trash([id]))
        try await h.engine.perform(.deletePermanently([id]))
        await #expect(throws: BackendError.offline) { try await h.engine.sendPendingActions() }
        await #expect(throws: BackendError.offline) { try await h.engine.refresh() }
        #expect(try await !h.subjects(.trash).contains("Message 3"))
        await h.backend.clearFailures()
        // The cleanup after a synchronization must not drop what still has to be deleted.
        try await h.store.purgeLost(before: Date().addingTimeInterval(60), account: h.account)
        try await settle(h)
        #expect(await h.backend.headersByMailbox().values.joined().allSatisfy { $0.subject != "Message 3" })
        #expect(try await h.detail(id) == nil)
    }

    /// The message has just been moved to Trash, and with folders its new server id is not known yet.
    @Test(arguments: modes) func deletionRightAfterTrash(mode: ContainerKind) async throws {
        var holding: HoldingBackend!
        let h = try await harness(mode) { base in
            holding = HoldingBackend(base)
            return holding
        }
        let backend: HoldingBackend = holding, id = try await h.row("Message 3").id
        await backend.hold(.apply)
        try await h.engine.perform(.trash([id]))
        async let sending: Void = h.engine.sendPendingActions()
        try await eventually { await backend.isHolding(.apply) }
        try await h.engine.perform(.deletePermanently([id]))
        await backend.release(.apply)
        try await sending
        try await settle(h)
        #expect(await h.backend.headersByMailbox().values.joined().allSatisfy { $0.subject != "Message 3" })
        #expect(try await h.detail(id) == nil)
    }

    @Test(arguments: modes) func refusedDeletionShowsTheMessageAgain(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let before = try await h.list(.trash), counts = try await h.mailbox(.trash)
        await h.backend.injectFailure(.server(status: 403, message: "No"), for: .apply)
        try await h.engine.perform(.deletePermanently([before[0].id]))
        #expect(try await h.list(.trash).count == before.count - 1)
        try await h.engine.sendPendingActions()
        #expect(try await h.list(.trash) == before)
        #expect(try await h.mailbox(.trash) == counts)
        let failed = try #require(try await h.store.failedActions(of: h.account).fetch().first)
        #expect(failed.action == .deletePermanently)
        try await h.engine.retryFailedAction(failed.id)
        try await settle(h)
        #expect(try await h.list(.trash).count == before.count - 1)
    }

    /// Another message with the same Message-ID is not deleted with it.
    @Test func deletionSparesCopies() async throws {
        let h = try await harness(.folders)
        let bill = try await h.row("Old bill", in: .trash).id
        await h.backend.setPersistentFailure(.offline)
        try await h.engine.perform(.deletePermanently([bill]))
        await h.backend.clearFailures()
        var copy = try await h.remoteHeader("Old bill")
        let inbox = try #require(await h.backend.mailboxID(for: .inbox))
        copy.id = RemoteMessageID("INBOX;900")
        copy.mailboxes = [inbox]
        _ = try await h.store.applyFound([copy], ids: [copy.id], account: h.account)
        let row = try #require(try await h.store.localIDs([copy.id], account: h.account).first)
        #expect(row != bill)
        try await h.engine.sendPendingActions()
        #expect(await h.backend.appliedMutations() == [.deletePermanently([RemoteMessageID("Trash;1")])])
    }

    @Test(arguments: modes) func emptyTrashAndJunk(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        // One of the messages has just been taken out: it must survive although the server does not know yet.
        let bill = try await h.row("Old bill", in: .trash).id
        try await h.engine.perform(.moveToInbox([bill]))
        try await h.engine.perform(.trash([h.row("Message 1").id]))
        let trash = try await h.mailbox(.trash).id
        #expect(try await h.engine.emptyMailbox(trash) == 2)
        #expect(try await h.list(.trash).isEmpty)
        #expect(try await h.mailbox(.trash).totalCount == 0)
        #expect(try await h.subjects().contains("Old bill"))
        #expect(try await h.engine.emptyMailbox(h.mailbox(.junk).id) == 1)
        #expect(try await h.engine.emptyMailbox(trash) == 0)
        try await settle(h)
        #expect(try await h.isOnServer("Old bill", in: .inbox))
        let inbox = try await h.mailbox(.inbox).id
        await #expect(throws: EngineError.invalidTarget) { try await h.engine.emptyMailbox(inbox) }
    }

    /// Also what the list has not been scrolled to.
    @Test(arguments: modes) func emptyALargeTrash(mode: ContainerKind) async throws {
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        let extra = (0..<450).map {
            FakeMessage(key: 3000 + $0, from: ann, to: [owner], subject: "Old \($0)", text: "", date: date.addingTimeInterval(Double($0)),
                        location: .role(.trash))
        }
        let h = try await Harness(mode, data: dataset(extra: extra))
        try await h.engine.refresh()
        let trash = try await h.mailbox(.trash).id
        try await h.engine.open(trash)
        #expect(try await h.engine.emptyMailbox(trash) == 450)
        #expect(try await h.list(.trash).isEmpty)
        try await h.engine.refresh()
        try await h.expectConverged([.inbox, .trash])
    }

    @Test(arguments: modes) func emptyingOfflineDeletesNothing(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let trash = try await h.mailbox(.trash).id, before = try await h.list(.trash)
        await h.backend.setPersistentFailure(.offline)
        await #expect(throws: BackendError.offline) { try await h.engine.emptyMailbox(trash) }
        #expect(try await h.list(.trash) == before)
        await h.backend.clearFailures()
        try await settle(h)
    }

    @Test(arguments: modes) func deletionOnlyWhereSupported(mode: ContainerKind) async throws {
        let backend = FakeBackend(mode: mode, dataset: Self.data(), deletesPermanently: false)
        let h = try await Harness(mode, backend: backend)
        try await h.engine.refresh()
        let trash = try await h.mailbox(.trash).id
        try await h.engine.open(trash)
        let bill = try await h.row("Old bill", in: .trash).id
        await #expect(throws: EngineError.permanentDeletionNotSupported) { try await h.engine.perform(.deletePermanently([bill])) }
        await #expect(throws: EngineError.permanentDeletionNotSupported) { try await h.engine.emptyMailbox(trash) }
        #expect(try await h.list(.trash).count == 2)
    }
}
