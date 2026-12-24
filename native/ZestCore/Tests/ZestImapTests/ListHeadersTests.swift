import Foundation
import Testing
import ZestCore
@testable import ZestImap

@Suite struct ImapListHeadersTests {
    private let lines = "List-Id: \"Weekly\"\n <Letter.Weekly.example>\nList-Unsubscribe: <mailto:leave@weekly.example>,\n <https://weekly.example/u>\n"

    @Test func headersOfTheListSayIt() async throws {
        let mailbox = try await Mailbox(count: 1)
        mailbox.imap.add(mail("Issue 1", extra: lines), to: "INBOX")
        mailbox.imap.add(mail("Notice", extra: "Precedence: bulk\n"), to: "INBOX")
        let page = try await mailbox.backend.page(of: .init("INBOX"), before: nil, limit: 10)
        let lists = Dictionary(uniqueKeysWithValues: page.headers.map { ($0.subject, $0.list) })
        #expect(lists["Issue 1"] == ListHeaders(listID: "letter.weekly.example", offersUnsubscribe: true, isBulk: true))
        #expect(lists["Notice"] == ListHeaders(isBulk: true) && lists["Message 1"] == ListHeaders())
    }

    @Test func onlyTheFieldsAreAskedFor() async throws {
        let mailbox = try await Mailbox(count: 1)
        let uid = mailbox.imap.add(mail("Issue 1", extra: lines), to: "INBOX")
        mailbox.imap.add(mail("Filed", extra: "List-Id: <team.example.com>\n"), to: "Work")
        #expect(mailbox.backend.capabilities.listHeaderBatch > 0)
        mailbox.imap.clearLog()
        let found = try await mailbox.backend.fetchListHeaders([mailbox.id(uid), mailbox.id(1), mailbox.id(1, in: "Work"), mailbox.id(77), .init("junk"), .init("Nowhere:1:1")])
        #expect(found == [mailbox.id(uid): ListHeaders(listID: "letter.weekly.example", offersUnsubscribe: true, isBulk: true),
                          mailbox.id(1): ListHeaders(), mailbox.id(1, in: "Work"): ListHeaders(listID: "team.example.com", isBulk: true)])
        let fetches = mailbox.imap.commands.filter { $0.uppercased().contains("FETCH") }
        #expect(!fetches.isEmpty && fetches.allSatisfy { !$0.contains("BODYSTRUCTURE") && !$0.contains("ENVELOPE") }, "\(fetches)")
        #expect(mailbox.imap.messages(in: "INBOX").allSatisfy { !$0.flags.contains("\\Seen") }, "looking does not mark as read")
    }
}
