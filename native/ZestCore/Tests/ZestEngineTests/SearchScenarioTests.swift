import Foundation
import Testing
import ZestCore
import ZestSearch
import ZestStore
@testable import ZestEngine

/// Search scenarios end to end: server, database, results. Wired together as in the
/// app's `SearchModel`.
@Suite(.timeLimit(.minutes(1))) struct SearchScenarioTests {
    private let anna = EmailAddress(name: "Anna Petrova", email: "anna@example.com")
    private let news = EmailAddress(name: "News", email: "news@letters.example")

    private func mail(_ key: Int, day: Double, from: EmailAddress, to: EmailAddress, _ subject: String, _ text: String = "Text",
                      in role: MailboxRole = .inbox) -> FakeMessage {
        FakeMessage(key: key, from: from, to: [to], subject: subject, text: text,
                    date: Date(timeIntervalSince1970: 1_700_000_000 + day * 86400), location: .role(role))
    }

    /// Three latest messages are loaded in Inbox, everything else is only on the server.
    private func harness(_ mode: ContainerKind) async throws -> Harness {
        let me = owner, boris = EmailAddress(name: "Boris", email: "boris@example.com")
        let extra = [
            mail(901, day: -50, from: anna, to: me, "Договор аренды"),
            mail(902, day: -49, from: anna, to: me, "Планы на лето"),
            mail(903, day: -48, from: boris, to: me, "Договор поставки"),
            mail(904, day: -47, from: me, to: anna, "Вопрос Анне", in: .sent),
        ] + (0..<5).map { mail(910 + $0, day: -40 + Double($0), from: news, to: me, "Digest \($0)", "Interview with Anna Petrova") }
        let h = try await Harness(mode, data: dataset(extra: extra), configure: { $0.pageSize = 3 })
        try await h.engine.refresh()
        return h
    }

    private func results(_ h: Harness, _ text: String, _ participant: ParticipantFilter? = nil, including: [MessageID] = []) async throws -> [String] {
        let query = SearchQuery(text, participant: participant, syntax: [.phrases, .operators])
        guard case .match(let expression) = FullTextQuery(query) else { return [] }
        let address = participant.map { filter in
            let fields: Set<SearchAddress.Field> = switch filter.role {
            case .with: Set(SearchAddress.Field.allCases)
            case .from: [.from]
            case .to: [.to]
            case .cc: [.cc]
            }
            return SearchAddress(email: filter.email, fields: fields)
        }
        let found = try await h.store.searchCandidates(expression: expression, address: address, weights: SearchWeights(), in: h.account,
                                                       mailbox: nil, including: including).fetch()
        let messages = found.messages.map { candidate in
            SearchableMessage(id: RemoteMessageID(String(candidate.row.id.rawValue)),
                              threadID: candidate.row.threadID.map { RemoteThreadID(String($0.rawValue)) },
                              rfcMessageID: candidate.rfcMessageID, from: candidate.row.from, to: candidate.row.to, cc: candidate.cc,
                              subject: candidate.row.subject, preview: candidate.row.preview, date: candidate.row.date)
        }
        let subjects = Dictionary(uniqueKeysWithValues: found.messages.map { (String($0.row.id.rawValue), $0.row.subject) })
        return arrangeSearchResults(messages, query: query, containers: found.containers, context: SearchRankingContext(people: []))
            .compactMap { subjects[$0.id.rawValue] }
    }

    private func onServer(_ h: Harness, _ text: String, _ participant: ParticipantFilter? = nil) async throws -> [MessageID] {
        try await h.engine.search(ServerSearch(text: text, participant: participant.map { .init(email: $0.email, role: $0.role) })).messages
    }

    /// The person was only written to: they are found in Sent, and "From" does not invent messages from them.
    @Test(arguments: modes) func recipientWeOnlyWroteTo(mode: ContainerKind) async throws {
        let me = owner, vera = EmailAddress(name: "Vera", email: "vera@example.com")
        let h = try await Harness(mode, data: dataset(extra: [mail(901, day: -50, from: me, to: vera, "Привет, Вера", in: .sent)]),
                                  configure: { $0.pageSize = 3 })
        try await h.engine.refresh()
        let with = ParticipantFilter(email: vera.email, role: .with), from = ParticipantFilter(email: vera.email, role: .from)
        let found = try await onServer(h, "", with)
        #expect(try await results(h, "", with, including: found) == ["Привет, Вера"])
        let none = try await onServer(h, "", from)
        #expect(none.isEmpty)
        #expect(try await results(h, "", from, including: none).isEmpty)
    }

    /// Newsletters mention Anna: they are found by name but not by the chosen person.
    @Test(arguments: modes) func personExcludesMentions(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let byName = try await onServer(h, "Anna")
        #expect(try await results(h, "Anna", including: byName).count(where: { $0.hasPrefix("Digest") }) == 5)
        let filter = ParticipantFilter(email: anna.email, role: .with)
        let byPerson = try await onServer(h, "", filter)
        #expect(try await results(h, "", filter, including: byPerson) == ["Вопрос Анне", "Планы на лето", "Договор аренды"])
    }

    /// The name is in the sender, "договор" in the subject. At first the message is not on the Mac, then it is
    /// already in the database.
    @Test(arguments: modes) func nameAndWordColdAndWarm(mode: ContainerKind) async throws {
        let h = try await harness(mode)
        #expect(try await results(h, "Anna договор").isEmpty)
        let found = try await onServer(h, "Anna договор")
        #expect(try await results(h, "Anna договор", including: found) == ["Договор аренды"])
        // A warmed-up database manages without the server.
        #expect(try await results(h, "Anna договор") == ["Договор аренды"])
    }
}
