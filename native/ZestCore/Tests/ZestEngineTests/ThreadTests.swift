import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

@Suite(.timeLimit(.minutes(1))) struct ThreadTests {
    /// Ann's question, the user's answer in Sent, Ann's reply: only the last one is in the loaded part of Inbox.
    private func harness(_ mode: ContainerKind) async throws -> Harness {
        let old = Date(timeIntervalSince1970: 1_600_000_000), new = Date(timeIntervalSince1970: 1_800_000_000)
        func message(_ key: Int, _ from: EmailAddress, _ subject: String, _ date: Date, _ role: MailboxRole, replyTo: Int? = nil) -> FakeMessage {
            FakeMessage(key: key, from: from, to: [from == owner ? ann : owner], subject: subject, text: subject, date: date,
                        isRead: true, location: .role(role), replyTo: replyTo)
        }
        let h = try await Harness(mode, data: dataset(extra: [
            message(2001, ann, "Question", old, .archive), message(2002, owner, "Re: Answer", old.addingTimeInterval(60), .sent, replyTo: 2001),
            message(2003, ann, "Re: Binned", old.addingTimeInterval(90), .trash, replyTo: 2002),
            message(2004, ann, "Re: Thanks", new, .inbox, replyTo: 2002),
        ]), configure: { $0.pageSize = 3 })
        try await h.engine.refresh()
        return h
    }

    private func conversation(_ h: Harness) async throws -> [String] {
        let row = try await h.row("Re: Thanks")
        return try await h.store.conversation(#require(row.threadID), including: row.id).fetch().map(\.row.subject)
    }

    @Test func downloadsTheRestOfTheThread() async throws {
        let h = try await harness(.labels)
        #expect(try await conversation(h) == ["Re: Thanks"])
        let thread = try #require(try await h.row("Re: Thanks").threadID), inbox = try await h.subjects()
        try await h.engine.loadThread(thread)
        // Without the one in Trash; the lists don't change.
        #expect(try await conversation(h) == ["Question", "Re: Answer", "Re: Thanks"])
        #expect(try await h.subjects() == inbox)
        // Known messages are not requested again.
        let calls = await h.backend.callCount(.fetchHeaders)
        try await h.engine.loadThread(thread)
        #expect(await h.backend.callCount(.fetchHeaders) == calls)
    }

    @Test func openMessageIsThereEvenInTrash() async throws {
        let h = try await harness(.labels)
        try await h.engine.loadThread(#require(try await h.row("Re: Thanks").threadID))
        let binned = try await h.known("Re: Binned")
        let row = try #require(try await h.store.rows([binned]).fetch().first)
        let shown = try await h.store.conversation(#require(row.threadID), including: binned).fetch().map(\.row.subject)
        #expect(shown == ["Question", "Re: Answer", "Re: Binned", "Re: Thanks"])
    }

    /// A server without threads is not asked; the thread is what the database has.
    @Test func foldersUseTheDatabase() async throws {
        let h = try await harness(.folders)
        try await h.engine.loadThread(#require(try await h.row("Re: Thanks").threadID))
        #expect(await h.backend.callCount(.thread) == 0)
        try await h.engine.open(h.mailbox(.sent).id)
        #expect(try await conversation(h) == ["Re: Answer", "Re: Thanks"])
    }

    @Test func offlineIsAnError() async throws {
        let h = try await harness(.labels)
        let thread = try #require(try await h.row("Re: Thanks").threadID)
        await h.backend.setPersistentFailure(.offline)
        await #expect(throws: (any Error).self) { try await h.engine.loadThread(thread) }
        #expect(try await conversation(h) == ["Re: Thanks"])
    }
}
