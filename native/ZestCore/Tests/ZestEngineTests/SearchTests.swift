import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

@Suite(.timeLimit(.minutes(1))) struct ServerSearchTests {
    private func harness(_ mode: ContainerKind, wrapping wrap: (FakeBackend) -> any MailBackend = { $0 }) async throws -> Harness {
        let h = try await Harness(mode, wrapping: wrap, configure: { $0.pageSize = 3 })
        try await h.engine.refresh()
        return h
    }
    private func subjects(_ h: Harness, _ ids: [MessageID]) async throws -> [String] {
        try await h.store.rows(ids).fetch().map(\.subject)
    }

    /// The message is not on the Mac: the server finds it, it stays in the database, but the container's list
    /// does not change.
    @Test(arguments: modes) func findsOldMail(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        #expect(try await h.subjects() == ["Message 6", "Message 5", "Message 4"])
        let page = try await h.engine.search(ServerSearch(text: "message"))
        #expect(try await subjects(h, page.messages) == (1...6).reversed().map { "Message \($0)" })
        #expect(page.next == nil)
        #expect(try await h.subjects() == ["Message 6", "Message 5", "Message 4"])
        // Known messages are not requested again.
        let calls = await h.backend.callCount(.fetchHeaders)
        #expect(page.downloaded == 3)
        #expect(try await h.engine.search(ServerSearch(text: "message")).downloaded == 0)
        #expect(await h.backend.callCount(.fetchHeaders) == calls)
        // Scrolling reaches the found ones as usual.
        try await h.engine.loadMore(h.mailbox(.inbox).id)
        #expect(try await h.subjects().count == 6)
        try await h.expectConverged()
    }

    @Test(arguments: modes) func pagesWithoutRepeats(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        await h.backend.setSearchPageSize(4)
        let first = try await h.engine.search(ServerSearch(text: "message"))
        let second = try await h.engine.search(ServerSearch(text: "message"), from: first.next)
        #expect(first.messages.count == 4 && second.messages.count == 2 && second.next == nil)
        #expect(Set(first.messages + second.messages).count == 6)
    }

    /// A message from an unopened container then lives like all the others: changes on the server reach it.
    @Test(arguments: modes) func foundMailStaysInSync(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let page = try await h.engine.search(ServerSearch(text: "filed"))
        let id = try #require(page.messages.first)
        #expect(try await h.store.rows([id]).fetch().first?.isFlagged == false)
        try await h.backend.remoteSetFlagged(h.remote("Filed"), true)
        try await h.engine.refresh()
        #expect(try await h.store.rows([id]).fetch().first?.isFlagged == true)
        // The action concerns exactly this one.
        try await h.engine.perform(.setFlagged([id], false))
        try await h.engine.sendPendingActions()
        #expect(try await h.remoteHeader("Filed").isFlagged == false)
        try await h.engine.open(h.mailbox(named: "Work").id)
        #expect(try await h.store.messages(in: h.mailbox(named: "Work").id, limit: 10).fetch().map(\.id) == [id])
    }

    /// The response was assembled before the change but arrived after it.
    @Test(arguments: modes) func staleAnswerDoesNotReturnDeletedMail(mode: ContainerKind) async throws {
        let backend = FakeBackend(mode: mode, dataset: dataset()), holding = HoldingBackend(backend)
        let h = try await Harness(mode, backend: backend, wrapping: { _ in holding }, configure: { $0.pageSize = 3 })
        try await h.engine.refresh()
        await holding.hold(.search)
        let search = Task { try await h.engine.search(ServerSearch(text: "message")) }
        try await eventually { await holding.isHolding(.search) }
        try await backend.remoteDelete(h.remote("Message 1"))
        try await h.engine.refresh()
        await holding.release(.search)
        #expect(try await subjects(h, search.value.messages) == (2...6).reversed().map { "Message \($0)" })
    }

    @Test(arguments: modes) func scopeAndPerson(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let trash = try #require(await h.backend.mailboxID(for: .trash))
        let trashed = try await h.backend.deliver(from: EmailAddress(email: "bob@example.com"), subject: "Zebra", to: trash)
        #expect(try await h.engine.search(ServerSearch(text: "zebra")).messages.isEmpty)
        let inTrash = try await h.engine.search(ServerSearch(text: "zebra", mailbox: h.mailbox(.trash).id))
        #expect(try await h.store.localIDs([trashed], account: h.account) == inTrash.messages)
        let fromAnn = try await h.engine.search(ServerSearch(text: "", participant: .init(email: ann.email, role: .from)))
        #expect(fromAnn.messages.count == 8)
        #expect(try await h.engine.search(ServerSearch(text: "", participant: .init(email: ann.email, role: .cc))).messages.isEmpty)
        await #expect(throws: StoreError.mailboxNotFound) {
            try await h.engine.search(ServerSearch(text: "a", mailbox: MailboxID(rawValue: 999)))
        }
    }

    @Test(arguments: modes) func offlineIsReported(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        await h.backend.injectFailure(.offline, for: .search, count: 1)
        await #expect(throws: BackendError.offline) { try await h.engine.search(ServerSearch(text: "message")) }
        #expect(h.engine.status.connection == .offline)
        // The response arrived but the headers did not: nothing extra in the database, a repeat finds
        // everything.
        await h.backend.injectFailure(.offline, for: .fetchHeaders, count: 1)
        await #expect(throws: BackendError.offline) { try await h.engine.search(ServerSearch(text: "message")) }
        #expect(try await h.engine.search(ServerSearch(text: "message")).messages.count == 6)
    }
}
