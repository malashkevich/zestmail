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

    // MARK: - Operators

    /// Read, starred, old, with files, in folders: for the operators. Only the three newest are loaded.
    private func operatorHarness(_ mode: ContainerKind) async throws -> Harness {
        let me = owner, boris = EmailAddress(name: "Boris Lee", email: "boris@example.com")
        let file = FakeAttachment(filename: "Q4 report.pdf", mimeType: "application/pdf", data: Data("%PDF".utf8))
        var starred = mail(902, day: 21, from: boris, to: me, "Starred plan", "about the budget")
        starred.isFlagged = true
        starred.isRead = false
        var attached = mail(903, day: -30, from: anna, to: me, "Files for the budget")
        attached.attachments = [file]
        attached.cc = [boris]
        let extra = [mail(901, day: 20, from: anna, to: me, "Fresh budget"), starred, attached,
                     mail(904, day: -60, from: me, to: anna, "Budget question", in: .sent),
                     mail(905, day: -10, from: boris, to: me, "Thrown budget", in: .trash)]
        let h = try await Harness(mode, data: dataset(extra: extra), configure: { $0.pageSize = 3 })
        try await h.engine.refresh()
        return h
    }

    /// The local answer before the server and after it, as `SearchModel` puts them together.
    private func search(_ h: Harness, _ text: String) async throws -> (local: [String], all: [String]) {
        let query = SearchQuery(text, syntax: [.phrases, .operators], me: owner.email)
        var limits = SearchLimits(conditions: query.conditions)
        let containers = try await h.store.mailboxes(of: h.account).fetch().map { SearchContainer(id: $0.id, title: $0.name, path: $0.name, role: $0.role) }
        for item in query.containers {
            let id = try #require(SearchContainer.find(item.name, in: containers)?.id)
            if item.isNegated { limits.excludedMailboxes.append(id) } else { limits.mailboxes.append(id) }
        }
        let expression: String? = if case .match(let text) = FullTextQuery(query) { text } else { nil }
        let address = query.participant.map { SearchAddress(email: $0.email, fields: $0.role == .from ? [.from] : $0.role == .to ? [.to] : Set(SearchAddress.Field.allCases)) }
        func subjects(_ found: [MessageID]) async throws -> [String] {
            try await h.store.searchCandidates(expression: expression, address: address, in: h.account, limits: limits, including: found).fetch().messages.map(\.row.subject)
                .filter { $0.lowercased().contains("budget") || $0.contains("plan") }
        }
        let local = try await subjects([])
        let page = try await h.engine.search(ServerSearch(text: query.text, participant: query.participant.map { .init(email: $0.email, role: $0.role) },
                                                          conditions: query.conditions, mailboxes: limits.mailboxes, excludedMailboxes: limits.excludedMailboxes))
        limits.trustsServerFilenames = page.checkedFilenames
        return (local, try await subjects(page.messages))
    }

    @Test(arguments: modes) func operators(mode: ContainerKind) async throws {
        let cases: [(String, [String])] = [
            ("budget", ["Starred plan", "Fresh budget", "Files for the budget", "Budget question"]),
            ("budget from:anna", ["Fresh budget", "Files for the budget"]),
            ("budget from:petrova,lee", ["Starred plan", "Fresh budget", "Files for the budget"]),
            ("budget -from:anna", ["Starred plan", "Budget question"]),
            ("cc:boris", ["Files for the budget"]),
            ("from:me subject:budget", ["Budget question"]),
            ("with:\"anna petrova\" budget", ["Fresh budget", "Files for the budget", "Budget question"]),
            ("subject:budget", ["Fresh budget", "Files for the budget", "Budget question"]),
            ("budget -subject:budget", ["Starred plan"]),
            ("budget -question -starred", ["Fresh budget", "Files for the budget"]),
            ("budget is:unread", ["Starred plan"]), ("budget is:read", ["Fresh budget", "Files for the budget", "Budget question"]),
            ("is:starred", ["Starred plan"]), ("budget -is:flagged", ["Fresh budget", "Files for the budget", "Budget question"]),
            ("has:attachment", ["Files for the budget"]), ("budget -has:attachment", ["Starred plan", "Fresh budget", "Budget question"]),
            ("budget after:2023-11-20", ["Starred plan", "Fresh budget"]), ("budget before:2023-10-01", ["Budget question"]),
            ("budget on:2023-10", ["Files for the budget"]),
            ("budget newer_than:1d", []), ("budget older_than:1m", ["Starred plan", "Fresh budget", "Files for the budget", "Budget question"]),
            ("in:sent", ["Budget question"]), ("budget in:trash", ["Thrown budget"]), ("budget -in:sent", ["Starred plan", "Fresh budget", "Files for the budget"]),
        ]
        for (text, expected) in cases {
            // A new mailbox every time: a search leaves what it has found in the database.
            let h = try await operatorHarness(mode)
            let found = try await search(h, text)
            #expect(found.all == expected, "\(text)")
            #expect(Set(found.local).isSubset(of: expected), "\(text) before the server")
            #expect(try await search(h, text).local == expected, "\(text) from the database alone")
        }
    }

    /// Servers know nothing of VIPs: they look for the rest of the query, and for nothing if there is no rest.
    @Test(arguments: modes) func conditionsOnlyThisMacKnows(mode: ContainerKind) async throws {
        let h = try await operatorHarness(mode)
        try await h.store.setVIP(anna.email, true, account: h.account)
        #expect(try await search(h, "budget is:vip").all == ["Fresh budget", "Files for the budget"])
        #expect(try await search(h, "budget -is:vip").all == ["Starred plan", "Budget question"])
        let alone = try await h.engine.search(ServerSearch(text: " ", conditions: [SearchCondition(.local(.vip))]))
        #expect(alone == ServerSearchPage(messages: [], downloaded: 0, next: nil))
    }

    /// Only a backend that can compare the names of files finds a message whose body is not here.
    @Test(arguments: modes) func filenames(mode: ContainerKind) async throws {
        let h = try await operatorHarness(mode)
        #expect(try await search(h, "filename:report").all == (mode == .labels ? ["Files for the budget"] : []))
        _ = try await search(h, "files")
        try await h.engine.loadBody(h.known("Files for the budget"))
        for text in ["filename:report", "filename:pdf", "filename:\"q4 report\""] {
            #expect(try await search(h, text).local == ["Files for the budget"], "\(text)")
        }
        #expect(try await search(h, "filename:docx").all.isEmpty)
        #expect(try await search(h, "files -filename:pdf").all.isEmpty)
    }

    /// Another account's containers are refused, as everywhere in the engine.
    @Test(arguments: modes) func foreignContainer(mode: ContainerKind) async throws {
        let h = try await operatorHarness(mode), other = try await Harness(mode, store: h.store, email: "other@example.com")
        try await other.engine.refresh()
        let foreign = try await other.mailbox(.inbox).id
        await #expect(throws: StoreError.mailboxNotFound) { _ = try await h.engine.search(ServerSearch(text: "x", mailboxes: [foreign])) }
        await #expect(throws: StoreError.mailboxNotFound) { _ = try await h.engine.search(ServerSearch(text: "x", excludedMailboxes: [foreign])) }
    }
}
