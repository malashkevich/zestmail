import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

/// Folders and labels made by the user.
@Suite struct MailboxTests {
    @Test(arguments: modes) func createNestedAndUse(_ mode: ContainerKind) async throws {
        let harness = try await Harness(mode, data: dataset(5))
        try await harness.engine.start()
        try await harness.engine.refresh()
        let clients = try await harness.engine.createMailbox(named: "  Clients ")
        let inner = try await harness.engine.createMailbox(named: "Acme", in: clients)
        let items = try await harness.store.mailboxes(of: harness.account).fetch()
        #expect(items.first { $0.id == clients }?.name == "Clients")
        #expect(items.first { $0.id == inner }?.parentID == clients)
        await #expect(throws: EngineError.invalidMailboxName("“clients” already exists.")) { try await harness.engine.createMailbox(named: "clients") }
        await #expect(throws: EngineError.invalidMailboxName("Enter a name.")) { try await harness.engine.createMailbox(named: " ") }
        let row = try #require(try await harness.list().first)
        _ = try await harness.engine.perform(.move([row.id], to: inner))
        try await harness.engine.sendPendingActions()
        #expect(try await harness.list(inner).map(\.id) == [row.id])
        try await harness.expectConverged()
        await harness.engine.stop()
    }

    @Test(arguments: modes) func renameKeepsIDsAndMessages(_ mode: ContainerKind) async throws {
        let harness = try await Harness(mode, data: dataset(5))
        try await harness.engine.start()
        try await harness.engine.refresh()
        let outer = try await harness.engine.createMailbox(named: "Outer"), inner = try await harness.engine.createMailbox(named: "Inner", in: outer)
        let ids = try await harness.list().map(\.id)
        _ = try await harness.engine.perform(.move([ids[0]], to: outer))
        _ = try await harness.engine.perform(.move([ids[1]], to: inner))
        try await harness.engine.open(outer)
        try await harness.engine.open(inner)
        try await harness.engine.renameMailbox(outer, to: "Renamed")
        let items = try await harness.store.mailboxes(of: harness.account).fetch()
        #expect(items.first { $0.id == outer }?.name == "Renamed" && items.first { $0.id == inner }?.parentID == outer)
        #expect(try await harness.list(outer).map(\.id) == [ids[0]])
        #expect(try await harness.list(inner).map(\.id) == [ids[1]])
        // The messages can be acted on afterwards.
        _ = try await harness.engine.perform(.setFlagged([ids[1]], true))
        try await harness.engine.sendPendingActions()
        try await harness.expectConverged()
        await harness.engine.stop()
    }

    @Test(arguments: modes) func deleteTakesNestedOnes(_ mode: ContainerKind) async throws {
        let harness = try await Harness(mode, data: dataset(5))
        try await harness.engine.start()
        try await harness.engine.refresh()
        let outer = try await harness.engine.createMailbox(named: "Outer"), inner = try await harness.engine.createMailbox(named: "Inner", in: outer)
        let ids = try await harness.list().map(\.id)
        _ = try await harness.engine.perform(.move([ids[0]], to: inner))
        try await harness.engine.deleteMailbox(outer)
        let items = try await harness.store.mailboxes(of: harness.account).fetch()
        #expect(!items.contains { $0.id == outer || $0.id == inner })
        #expect(harness.engine.capabilities.keepsMailOfDeletedMailbox == (mode == .labels))
        if mode == .labels {
            let all = try await harness.mailbox(.all).id
            try await harness.engine.open(all)
            #expect(try await harness.list(all).contains { $0.id == ids[0] })
        } else {
            try await harness.engine.refresh()
            #expect(try await harness.store.rows([ids[0]]).fetch().isEmpty)
        }
        try await harness.expectConverged()
        await harness.engine.stop()
    }

    @Test(arguments: modes) func refusals(_ mode: ContainerKind) async throws {
        let harness = try await Harness(mode, data: dataset(2))
        try await harness.engine.refresh()
        let inbox = try await harness.mailbox(.inbox).id, work = try await harness.mailbox(named: "Work").id
        await #expect(throws: EngineError.invalidTarget) { try await harness.engine.renameMailbox(inbox, to: "Mine") }
        await #expect(throws: EngineError.invalidTarget) { try await harness.engine.deleteMailbox(inbox) }
        await harness.backend.injectFailure(.offline, for: .renameMailbox)
        await #expect(throws: BackendError.offline) { try await harness.engine.renameMailbox(work, to: "Job") }
        #expect(try await harness.store.mailbox(work).fetch()?.name == "Work")
    }
}

private extension Harness {
    func list(_ mailbox: MailboxID) async throws -> [MessageRow] { try await store.messages(in: mailbox, limit: 1000).fetch() }
}
