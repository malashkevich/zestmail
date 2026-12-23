import Foundation
import Testing
import ZestCore
@testable import ZestSearch

@Suite struct SearchResultsTests {
    private func mail(_ id: String, day: Double, subject: String = "Other", preview: String = "", thread: String? = nil,
                      from: String = "ann@example.com", cc: [String] = [], rfc: String? = nil) -> SearchableMessage {
        SearchableMessage(id: .init(id), threadID: thread.map { .init($0) }, rfcMessageID: rfc, from: [.init(email: from)],
                          to: [.init(email: "me@example.com")], cc: cc.map { .init(email: $0) }, subject: subject,
                          preview: preview, date: Date(timeIntervalSince1970: day * 86_400))
    }

    private func rows(_ input: String, _ mail: [SearchableMessage], _ containers: ContainerKind = .labels) -> [SearchResultRow] {
        arrangeSearchResults(mail, query: SearchQuery(input, syntax: [.phrases, .operators]), containers: containers)
    }

    private func arrange(_ input: String, _ mail: [SearchableMessage], _ containers: ContainerKind = .labels) -> ([String], Int) {
        let rows = rows(input, mail, containers)
        return (rows.map(\.id.rawValue), rows.count { $0.section == .top })
    }

    @Test func bestMatchesFirstThenByDate() {
        let filler = (0..<6).map { mail("f\($0)", day: 100 + Double($0), preview: "a long letter that mentions the budget only once in passing") }
        let (ids, top) = arrange("budget", filler + [mail("exact", day: 1, subject: "Budget")])
        #expect(top == 3)
        #expect(ids.first == "exact")
        #expect(Set(ids).count == 7)
        let rest = ids.dropFirst(top).compactMap { Int($0.dropFirst()) }
        #expect(rest == rest.sorted(by: >))
    }

    /// A conversation is one row, but all messages found in it are available.
    @Test func threadIsOneRowWithItsMatches() {
        let rows = rows("budget", [
            mail("a1", day: 1, subject: "Budget", thread: "A"), mail("a2", day: 2, subject: "Budget", thread: "A"),
            mail("b", day: 3, subject: "Budget and more words here", thread: "B"),
        ])
        #expect(rows.map(\.id.rawValue) == ["a2", "b"])
        #expect(rows[0].matches.map(\.rawValue) == ["a2", "a1"])
    }

    /// Scenario 5: a contract in the archive and twenty later replies.
    @Test func oldContractWithManyReplies() {
        let replies = (1...20).map { mail("r\($0)", day: 100 + Double($0), subject: "Re: Договор", preview: "ок", thread: "T") }
        let rows = rows("договор", replies + [mail("contract", day: 1, subject: "Договор", preview: "подпишите", thread: "T")])
        #expect(rows.count == 1)
        #expect(rows.first?.id.rawValue == "contract")
        #expect(rows.first?.matches.count == 21)
    }

    /// Scenario 6: the same subject does not yet make messages one conversation.
    @Test func sameSubjectIsNotOneConversation() {
        #expect(rows("договор", [mail("a", day: 1, subject: "Re: Договор", thread: "A", rfc: "a@x"),
                                 mail("b", day: 2, subject: "Re: Договор", thread: "B", rfc: "b@x")]).count == 2)
        #expect(rows("договор", [mail("a", day: 1, subject: "Re: Договор", rfc: "a@x"),
                                 mail("b", day: 2, subject: "Re: Договор", rfc: "b@x")], .folders).count == 2)
    }

    @Test func personIsExactAndSortedByDate() {
        let letters = [mail("old", day: 1, thread: "A"), mail("new", day: 3, thread: "A"), mail("mid", day: 2, thread: "B"),
                       mail("alien", day: 9, from: "joann@example.com"),
                       mail("copy", day: 4, from: "bob@example.com", cc: ["Ann@Example.com"])]
        #expect(arrange("with:ann@example.com", letters) == (["new", "mid", "copy"], 0))
        #expect(rows("with:ann@example.com", letters).map(\.section) == [.other, .other, .copyOnly])
        #expect(arrange("from:ann@example.com", letters) == (["new", "mid"], 0))
        #expect(arrange("cc:ann@example.com", letters) == (["copy"], 0))
        #expect(rows("cc:ann@example.com", letters).first?.section == .other)
    }

    /// The last message of the conversation has the person in copy: their own message opens.
    @Test func personRowOpensDirectMessage() {
        let rows = rows("with:ann@example.com", [mail("own", day: 1, thread: "A"),
                                                 mail("copy", day: 5, thread: "A", from: "bob@example.com", cc: ["ann@example.com"])])
        #expect(rows.map(\.id.rawValue) == ["own"] && rows[0].section == .other && rows[0].matches.count == 2)
    }

    /// A match only in the body: the header has no query words, the message stays in the results with a mark.
    @Test func bodyOnlyMatchStays() {
        let rows = rows("секрет", [mail("a", day: 1), mail("b", day: 2), mail("c", day: 3, subject: "Секрет")])
        #expect(rows.map(\.id.rawValue) == ["c", "b", "a"])
        #expect(rows.map(\.isInText) == [false, true, true])
    }

    @Test func copiesCollapseOnlyInFolders() {
        let copies = [mail("inbox", day: 1, subject: "Budget", rfc: "x@y"), mail("archive", day: 1, subject: "Budget", rfc: "x@y")]
        #expect(arrange("budget", copies, .folders).0.count == 1)
        #expect(arrange("budget", copies, .labels).0.count == 2)
    }
}

@Suite struct SearchPeopleTests {
    private let anna = Correspondent(address: .init(name: "Анна Иванова", email: "anna@work.example"), received: 5, sent: 3, lastSent: january(5))
    private let other = Correspondent(address: .init(name: "Anna Smith", email: "anna@home.example"), received: 50)
    private let onlySent = Correspondent(address: .init(email: "client@firm.example"), sent: 1, lastSent: january(1))
    private var people: [MailPerson] {
        buildMailPeople(correspondents: [.init(address: .init(email: me), received: 9), other, anna, onlySent,
                                         .init(address: .init(email: "broken"))], owner: me)
    }
    private func suggest(_ query: String) -> [String] {
        suggestSearchPeople(people, query: query).map { $0.person.email + ($0.rest.isEmpty ? "" : " | " + $0.rest) }
    }

    /// The summary from the database gives the same people as going through the messages.
    @Test func correspondentsEqualMessages() {
        let letters = [letter(from: "a@x.org", to: me, "2026-01-02"), letter(from: me, to: "a@x.org", "2026-01-03"),
                       letter(from: me, to: "b@x.org", "2026-01-04")]
        let summary = [Correspondent(address: .init(email: "a@x.org"), received: 1, sent: 1, lastSent: january(3), lastSeen: january(3)),
                       Correspondent(address: .init(email: me)),
                       Correspondent(address: .init(email: "b@x.org"), sent: 1, lastSent: january(4), lastSeen: january(4))]
        let expected = Dictionary(uniqueKeysWithValues: buildMailPeople(messages: letters, owner: me).map { ($0.key, $0) })
        let actual = Dictionary(uniqueKeysWithValues: buildMailPeople(correspondents: summary, owner: me).map { ($0.key, $0) })
        #expect(actual.keys == expected.keys)
        for key in ["a@x.org", "b@x.org"] {
            #expect(actual[key]?.sent == expected[key]?.sent && actual[key]?.received == expected[key]?.received)
            #expect(actual[key]?.lastSent == expected[key]?.lastSent && actual[key]?.lastSeen == expected[key]?.lastSeen)
        }
    }

    /// Scenario 1: two Annas, the exact address comes first.
    @Test func twoAnnas() {
        #expect(suggest("anna") == ["anna@work.example", "anna@home.example"])
        #expect(suggest("anna@home.example") == ["anna@home.example"])
        #expect(suggest("client") == ["client@firm.example"])
    }

    @Test func personWithRestOfQuery() {
        #expect(suggest("анна договор") == ["anna@work.example | договор", "anna@home.example | договор"])
        #expect(suggest("договор анна иванова") == ["anna@work.example | договор"])
        #expect(suggest("Анна Иванова новый договор") == ["anna@work.example | новый договор"])
        #expect(suggest("anna@home.example счёт") == ["anna@home.example | счёт"])
        // An unfinished name next to other words is not considered a person.
        #expect(suggest("анн договор").isEmpty)
        #expect(suggest("договор на поставку").isEmpty)
        #expect(suggest("").isEmpty)
    }
}
