import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

/// What the sections of a Smart inbox are made from, as it comes through the engine.
@Suite(.timeLimit(.minutes(1))) struct InboxCategoryTests {
    private let letter = FakeMessage(key: 900, from: EmailAddress(name: "Weekly", email: "news@weekly.example"), to: [owner], subject: "Letter", text: "Hi",
                                     date: Date(timeIntervalSince1970: 1_700_100_000), isRead: false,
                                     headerLines: FakeMessage.listHeader(id: "letter.weekly.example", links: ["https://weekly.example/u"]))

    @Test(arguments: modes) func aNewsletterIsKnownWithoutItsBody(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(extra: [letter]))
        try await h.engine.refresh()
        #expect(try await h.list().filter(\.isBulk).map(\.subject) == ["Letter"])
        _ = try await h.backend.deliver(from: ann, subject: "From the list", headerLines: ["List-Id: <talk.example>"])
        try await h.engine.refresh()
        #expect(try await h.row("From the list").isBulk)
        #expect(await h.backend.callCount(.fetchRaw) == 0)
    }

    /// In folder mode the message gets another id on the server on the way there and back.
    @Test(arguments: modes) func aDecisionStaysWithAMovedMessage(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(extra: [letter]))
        try await h.engine.refresh()
        func category(_ id: MessageID) async throws -> InboxCategory? { try await h.store.inboxState(of: h.account).fetch().categories[id] }
        let id = try await h.row("Letter").id
        try await h.store.setCategory(.people, ofConversation: [id])
        let undo = try await h.engine.perform(.archive([id]))
        try await h.engine.refresh()
        #expect(try await !h.subjects().contains("Letter"))
        #expect(try await category(id) == .people)
        try await h.engine.undo(undo)
        try await h.engine.refresh()
        let back = try await h.row("Letter")
        #expect(try await category(back.id) == .people)
        #expect(back.isBulk)
    }
}
