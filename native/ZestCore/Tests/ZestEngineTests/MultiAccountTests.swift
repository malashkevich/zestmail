import Foundation
import Testing
import ZestCore
@testable import ZestStore
@testable import ZestEngine

/// Two engines over one database. The servers hold the same mail with the same ids, only the texts differ.
private struct Pair {
    let a: Harness, b: Harness
    var store: Store { a.store }

    init(_ first: ContainerKind, _ second: ContainerKind, store: Store? = nil,
         configure: @escaping (inout EngineConfiguration) -> Void = { _ in }) async throws {
        func data(_ name: String) -> FakeDataset {
            var data = dataset()
            for index in data.messages.indices { data.messages[index].text = "Body of \(name)" }
            return data
        }
        func settings(_ configuration: inout EngineConfiguration) {
            configuration.undoSendDelay = .zero
            configuration.sendVerifyDelay = .milliseconds(30)
            configure(&configuration)
        }
        a = try await Harness(first, data: data("A"), store: store, configure: settings)
        b = try await Harness(second, data: data("B"), store: a.store, email: "second@example.com", configure: settings)
    }

    func stop() async {
        await a.engine.stop()
        await b.engine.stop()
    }
}

private extension Harness {
    func text(_ id: MessageID) async throws -> String? { try await detail(id)?.body?.text?.trimmingCharacters(in: .whitespacesAndNewlines) }

    func sentCount(_ subject: String) async throws -> Int {
        let id = try #require(await backend.mailboxID(for: .sent))
        return await backend.headers(in: id).count { $0.subject == subject }
    }

    func send(_ subject: String) async throws {
        try await engine.send(try await engine.createDraft(DraftContent(to: [ann], subject: subject, html: "<p>Hi</p>")))
    }
}

@Suite(.timeLimit(.minutes(1))) struct MultiAccountEngines {
    /// Synchronization, an action on the same message and a send, all at the same time.
    @Test(arguments: modes, modes) func workSideBySide(_ first: ContainerKind, _ second: ContainerKind) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pair = try await Pair(first, second, store: try Store.open(directory: directory)) { $0.prefetchCount = 15 }
        let a = pair.a, b = pair.b
        async let startA: Void = a.engine.start()
        async let startB: Void = b.engine.start()
        async let refreshA: Void = a.engine.refresh()
        async let refreshB: Void = b.engine.refresh()
        _ = try await (startA, startB, refreshA, refreshB)

        let idA = try await a.row("Message 1").id, idB = try await b.row("Message 1").id
        #expect(idA != idB)
        async let actA: Void = a.engine.perform(.setFlagged([idA], true))
        async let actB: Void = b.engine.perform(.archive([idB]))
        async let sendA: Void = a.send("From A")
        async let sendB: Void = b.send("From B")
        async let newA = a.backend.deliver(subject: "New in A", date: Date())
        async let newB = b.backend.deliver(subject: "New in B", date: Date())
        _ = try await (actA, actB, sendA, sendB, newA, newB)

        for (one, own, foreign) in [(a, "A", "B"), (b, "B", "A")] {
            try await eventually("\(own) is sent") {
                let sent = try await one.sentCount("From \(own)"), drafts = try await one.store.drafts(of: one.account).fetch()
                return sent == 1 && drafts.isEmpty
            }
            try await one.engine.sendPendingActions()
            try await one.engine.refresh()
            try await eventually("\(own) has bodies") {
                let inbox = try await one.mailbox(.inbox).id
                return try await one.store.messagesWithoutBody(newest: 15, in: inbox).isEmpty
            }
            #expect(try await one.sentCount("From \(foreign)") == 0)
            #expect(await one.backend.callCount(.send) == 1)
            #expect(await one.backend.appliedMutations().count == 1)
            #expect(try await one.subjects().first == "New in \(own)")
            #expect(try await !one.subjects().contains("New in \(foreign)"))
            #expect(try await one.text(one.known("Message 2")) == "Body of \(own)")
            #expect(try await one.store.failedActions(of: one.account).fetch().isEmpty)
        }
        await pair.stop()
        try await a.expectConverged()
        try await b.expectConverged()
        #expect(try await a.row("Message 1").isFlagged)
        #expect(try await !b.subjects().contains("Message 1"))
    }

    /// The network of one mailbox says nothing about the other.
    @Test(arguments: modes) func failuresAreSeparate(_ mode: ContainerKind) async throws {
        let pair = try await Pair(mode, mode)
        try await pair.a.engine.refresh(); try await pair.b.engine.refresh()
        await pair.a.backend.setPersistentFailure(.authenticationRequired)
        await #expect(throws: BackendError.authenticationRequired) { try await pair.a.engine.refresh() }
        try await pair.a.engine.perform(.setRead([pair.a.row("Message 1").id], true))
        try await pair.b.engine.perform(.setRead([pair.b.row("Message 3").id], true))
        try await pair.b.engine.sendPendingActions()
        try await pair.b.engine.refresh()
        #expect(pair.a.engine.status.connection == .authenticationRequired && pair.b.engine.status.connection == .online)
        #expect(try await pair.store.pendingActions(of: pair.a.account).fetch().count == 1)
        try await pair.b.expectConverged()
    }

    @Test(arguments: modes) func serverSearchStaysInside(_ mode: ContainerKind) async throws {
        let pair = try await Pair(mode, mode) { $0.pageSize = 3 }
        try await pair.a.engine.refresh(); try await pair.b.engine.refresh()
        let found = try await pair.a.engine.search(ServerSearch(text: "message"))
        #expect(found.messages.count == 6 && found.downloaded == 3)
        func candidates(_ h: Harness) async throws -> Int {
            try await h.store.searchCandidates(expression: "\"message\"", in: h.account, including: found.messages).fetch().messages.count
        }
        #expect(try await candidates(pair.a) == 6)
        #expect(try await candidates(pair.b) == 3)
        #expect(try await pair.b.engine.search(ServerSearch(text: "message")).downloaded == 3)
        #expect(try await candidates(pair.b) == 6)
    }

    @Test(arguments: modes) func newMailIsAnnouncedByItsOwnEngine(_ mode: ContainerKind) async throws {
        let pair = try await Pair(mode, mode)
        try await pair.a.engine.refresh(); try await pair.b.engine.refresh()
        var newA = pair.a.engine.newMail().makeAsyncIterator(), newB = pair.b.engine.newMail().makeAsyncIterator()
        // One message to both addresses.
        try await pair.a.backend.deliver(subject: "To both", date: Date(), rfcMessageID: "both@x")
        try await pair.b.backend.deliver(subject: "To both", date: Date(), rfcMessageID: "both@x")
        try await pair.b.engine.refresh()
        #expect(await newB.next() == [try await pair.b.row("To both").id])
        try await pair.a.engine.refresh()
        #expect(await newA.next() == [try await pair.a.row("To both").id])
    }

    /// The window shows one account while the call goes to the other engine. The server ids coincide, so without a
    /// check the wrong mailbox would obey.
    @Test(arguments: modes) func foreignIdentifiersAreRefused(_ mode: ContainerKind) async throws {
        let pair = try await Pair(mode, mode)
        let a = pair.a, b = pair.b
        try await a.engine.refresh(); try await b.engine.refresh()
        let message = try await b.row("Message 1").id, work = try await b.mailbox(named: "Work").id
        let draft = try await b.engine.createDraft(DraftContent(to: [ann], subject: "Mine", html: "<p>B</p>"))
        let file = temporaryDirectory()
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try await b.engine.attach([file], to: draft) { _ in "text/plain" }
        let attachment = try #require(try await b.store.draft(draft).fetch()?.attachments.first)
        await b.backend.injectFailure(.server(status: 403, message: "no"), for: .apply)
        try await b.engine.perform(.setFlagged([b.row("Message 2").id], true))
        try await b.engine.sendPendingActions()
        let failed = try #require(try await b.store.failedActions(of: b.account).fetch().first)
        let before = try await b.store.drafts(of: b.account).fetch()
        await a.backend.resetCallCounts()

        await #expect(throws: StoreError.messageNotFound) { try await a.engine.loadBody(message) }
        await #expect(throws: StoreError.messageNotFound) { try await a.engine.createDraft(.reply, to: message) }
        await #expect(throws: StoreError.messageNotFound) { try await a.engine.editDraft(message) }
        await #expect(throws: (any Error).self) { try await a.engine.open(work) }
        await #expect(throws: (any Error).self) { try await a.engine.loadMore(work) }
        await #expect(throws: StoreError.mailboxNotFound) { try await a.engine.search(ServerSearch(text: "a", mailbox: work)) }
        await #expect(throws: EngineError.invalidTarget) { try await a.engine.perform(.move([a.row("Message 1").id], to: work)) }
        try await a.engine.perform(.trash([message]))
        try await a.engine.retryFailedAction(failed.id)
        try await a.engine.sendPendingActions()
        await #expect(throws: StoreError.draftNotFound) { try await a.engine.openDraft(draft) }
        await #expect(throws: StoreError.draftNotFound) { try await a.engine.saveDraft(draft, DraftContent(subject: "Changed")) }
        await #expect(throws: StoreError.draftNotFound) { try await a.engine.attach([file], to: draft) { _ in "text/plain" } }
        await #expect(throws: StoreError.draftNotFound) { try await a.engine.removeAttachment(attachment.id, from: draft) }
        await #expect(throws: StoreError.draftNotFound) { try await a.engine.send(draft) }
        await #expect(throws: StoreError.draftNotFound) { try await a.engine.undoSend(draft) }
        await #expect(throws: StoreError.draftNotFound) { try await a.engine.closeDraft(draft) }
        await #expect(throws: StoreError.draftNotFound) { try await a.engine.discardDraft(draft) }

        // The first server heard nothing, the second mailbox is as it was.
        #expect(await a.backend.appliedMutations().isEmpty)
        for operation in [FakeOperation.fetchRaw, .page, .search, .send] { #expect(await a.backend.callCount(operation) == 0, "\(operation)") }
        #expect(try await b.store.drafts(of: b.account).fetch() == before)
        #expect(try await b.store.failedActions(of: b.account).fetch() == [failed])
        #expect(try await b.store.paging(of: work).fetch() == MailboxPaging())
        #expect(try await b.subjects().contains("Message 1"))
        try await b.engine.loadBody(message)
        #expect(try await b.text(message) == "Body of B")
        #expect(try await b.engine.createDraft(.reply, to: message) != draft)
    }

    /// Signing out of one mailbox while the other one keeps working.
    @Test(arguments: modes, modes) func removalLeavesTheOtherWorking(_ first: ContainerKind, _ second: ContainerKind) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pair = try await Pair(first, second, store: try Store.open(directory: directory))
        let a = pair.a, b = pair.b
        for one in [a, b] {
            try await one.engine.refresh()
            try await one.engine.loadBody(one.known("Message 1"))
            try await one.engine.start()
        }
        let ids = try await b.list().map(\.id)
        async let work: Void = {
            for number in 1...10 {
                try await b.backend.deliver(subject: "During \(number)", date: Date())
                try await b.engine.refresh()
            }
        }()
        await a.engine.stop()
        try await pair.store.removeAccount(a.account)
        try await work

        #expect(try await pair.store.accounts().fetch().map(\.id) == [b.account])
        #expect(!exists(pair.store.filesDirectory.appending(path: "\(a.account.rawValue)")))
        let rest = Set(try await b.list().map(\.id))
        #expect(rest.isSuperset(of: ids) && rest.count == ids.count + 10)
        let body = try #require(try await b.detail(b.known("Message 1"))?.body)
        #expect(exists(body.rawURL))
        #expect(try await b.store.match("message", in: b.account).fetch().count == 6)
        try await b.engine.perform(.trash([b.row("Message 1").id]))
        try await b.send("Still here")
        try await eventually { try await b.sentCount("Still here") == 1 }
        try await b.engine.sendPendingActions()
        try await b.engine.refresh()
        await b.engine.stop()
        try await b.expectConverged()
        // A late call to the removed account does not bring anything back.
        await #expect(throws: (any Error).self) { try await a.engine.refresh() }
        #expect(try await pair.store.accounts().fetch().count == 1)
    }
}
