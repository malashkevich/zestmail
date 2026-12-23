import Foundation
import GRDB
import Testing
import ZestCore
@testable import ZestStore

@Suite struct StoreSearch {
    private func subjects(_ box: Box, _ expression: String, address: SearchAddress? = nil,
                          weights: SearchWeights = SearchWeights(), ranked: Int = 100, recent: Int = 200) async throws -> [String] {
        try await box.store.searchCandidates(expression: expression, address: address, weights: weights, in: box.account,
                                             ranked: ranked, recent: recent).fetch().messages.map(\.row.subject)
    }

    @Test func returnsEverythingRankingNeeds() async throws {
        let box = try await makeBox()
        var original = header("a", subject: "Budget", rfc: "a@x")
        original.cc = [.init(name: "Cc", email: "cc@example.com")]
        try await box.page([original])
        let found = try await box.store.searchCandidates(expression: "\"budget\"", in: box.account).fetch()
        #expect(found.containers == .labels)
        let candidate = try #require(found.messages.first)
        #expect(candidate.cc == original.cc && candidate.rfcMessageID == "a@x" && candidate.rank < 0)
        let folders = try await makeBox(.folders)
        #expect(try await folders.store.searchCandidates(expression: "\"x\"", in: folders.account).fetch().containers == .folders)
    }

    @Test func weightsDecideWhoIsRanked() async throws {
        let box = try await makeBox()
        var headers = [header("s", date: 1, subject: "zebra", preview: "other words"),
                       header("p", date: 2, subject: "other", preview: "zebra words")]
        headers += (0..<20).map { header("n\($0)", date: 0, subject: "noise", preview: "noise") }
        try await box.page(headers)
        #expect(try await subjects(box, "\"zebra\"", weights: .init(subject: 10, preview: 0.1), ranked: 1, recent: 0) == ["zebra"])
        #expect(try await subjects(box, "\"zebra\"", weights: .init(subject: 0.1, preview: 10), ranked: 1, recent: 0) == ["other"])
    }

    /// A broad query: the best matches are supplemented with the newest, without repeats.
    @Test func recentMailIsNeverLost() async throws {
        let box = try await makeBox()
        var headers = (0..<50).map { header("old\($0)", date: Double($0), subject: "report", preview: "") }
        headers.append(header("new", date: 9000, subject: "a very long subject that dilutes the only report", preview: "long text"))
        try await box.page(headers)
        #expect(try await subjects(box, "\"report\"", ranked: 5, recent: 0).allSatisfy { $0 == "report" })
        #expect(try await subjects(box, "\"report\"", ranked: 5, recent: 1).first?.hasPrefix("a very long") == true)
        #expect(try await subjects(box, "\"report\"", ranked: 100, recent: 100).count == 51)
    }

    /// The address is checked before LIMIT, exactly and with the role taken into account.
    @Test func addressIsExactAndFilteredBeforeLimit() async throws {
        let box = try await makeBox()
        var copied = header("cc", date: 5, subject: "copied", from: .init(email: "bob@example.com"))
        copied.cc = [.init(email: "ann@example.com")]
        var headers = [header("from", date: 1, subject: "wanted", from: .init(name: "A", email: "Ann@Example.com")), copied]
        headers += (0..<30).map { header("x\($0)", date: 100 + Double($0), subject: "longer", from: .init(email: "joann-ann@example.com")) }
        try await box.page(headers)
        let ann = "participants : \"ann example com\""
        #expect(try await subjects(box, ann, ranked: 3, recent: 3).allSatisfy { $0 == "longer" })
        #expect(try await subjects(box, ann, address: .init(email: "ann@example.com"), ranked: 3, recent: 3) == ["copied", "wanted"])
        #expect(try await subjects(box, ann, address: .init(email: " ANN@example.com", fields: [.from]), ranked: 3, recent: 3) == ["wanted"])
        #expect(try await subjects(box, ann, address: .init(email: "ann@example.com", fields: [.cc])) == ["copied"])
        #expect(try await subjects(box, ann, address: .init(email: "' OR 1=1 --")).isEmpty)
    }

    /// Trash and Junk only when named explicitly; a message moved there leaves the results.
    @Test(arguments: [ContainerKind.labels, .folders])
    func trashAndSpamAreExcluded(_ kind: ContainerKind) async throws {
        let box = try await makeBox(kind)
        try await box.store.write { db in try db.execute(sql: "UPDATE mailbox SET role = 'junk' WHERE remote_id = 'work'") }
        try await box.changes([header("a", subject: "zebra kept"), header("b", in: ["trash"], subject: "zebra trashed"),
                               header("c", in: ["work"], subject: "zebra spam"), header("d", in: ["archive"], subject: "zebra archived")])
        func found(_ mailbox: String? = nil, including: [MessageID] = [], _ text: String = "zebra") async throws -> Set<String> {
            Set(try await box.store.searchCandidates(expression: "\"\(text)\"", in: box.account, mailbox: mailbox.map { box[$0] },
                                                     including: including).fetch().messages.map(\.row.subject))
        }
        #expect(try await found() == ["zebra kept", "zebra archived"])
        #expect(try await found("trash") == ["zebra trashed"])
        #expect(try await found("work") == ["zebra spam"])
        #expect(try await found("inbox") == ["zebra kept"])
        // What the server found is added even without a match in the index, but this does not apply to Trash.
        let ids = try await box.store.localIDs([.init("a"), .init("b")], account: box.account)
        #expect(try await found(including: ids, "nothing") == ["zebra kept"])
        #expect(try await found("trash", including: ids, "nothing") == ["zebra trashed"])

        async let afterMove = firstValue(box.store.searchCandidates(expression: "\"zebra\"", in: box.account)) { $0.messages.count == 1 }
        try await box.changes([header("a", in: ["trash"], subject: "zebra kept")])
        #expect(try await afterMove.messages.map(\.row.subject) == ["zebra archived"])
    }

    @Test func invalidExpressionThrowsAndStoreSurvives() async throws {
        let box = try await makeBox()
        try await box.page([header("a", subject: "Budget")])
        for bad in ["\"", "AND", "nocolumn : x", "", "'); DROP TABLE message; --"] {
            await #expect(throws: (any Error).self, "\(bad)") { try await subjects(box, bad) }
        }
        #expect(try await subjects(box, "\"budget\"") == ["Budget"])
    }

    @Test func skipsDetachedAndOtherAccounts() async throws {
        let box = try await makeBox()
        try await box.page([header("a", subject: "Budget one"), header("b", subject: "Budget two")])
        let other = try await box.store.openAccount(kind: "test", email: "other@example.com")
        #expect(try await box.store.searchCandidates(expression: "\"budget\"", in: other).fetch().messages.isEmpty)
        try await box.store.write { db in
            try db.execute(sql: "UPDATE message SET detached_at = 1 WHERE subject = 'Budget one'")
        }
        #expect(try await subjects(box, "\"budget\"") == ["Budget two"])
    }

    /// A flag, a new message and a deletion are visible without a new query.
    @Test func observationFollowsChanges() async throws {
        let box = try await makeBox()
        try await box.page([header("a", subject: "Budget", read: false)])
        let query = box.store.searchCandidates(expression: "\"budg\"*", in: box.account)
        // A single subscription: otherwise the first read would be tested rather than the observation.
        var values = query.values.makeAsyncIterator()
        #expect(try await values.next()?.messages.map(\.row.isRead) == [false])
        try await box.changes([header("a", subject: "Budget", read: true)])
        #expect(try await values.next()?.messages.map(\.row.isRead) == [true])
        try await box.changes([header("b", date: 2000, subject: "New budget")])
        #expect(try await values.next()?.messages.map(\.row.subject) == ["New budget", "Budget"])
        try await box.changes(removing: ["a"])
        #expect(try await values.next()?.messages.map(\.row.subject) == ["New budget"])
    }

    /// Several thousand messages: the result is compared with a brute-force pass. More messages:
    /// ZEST_SEARCH_MESSAGES=50000.
    @Test func largeMailboxIsCorrectAndFast() async throws {
        let count = ProcessInfo.processInfo.environment["ZEST_SEARCH_MESSAGES"].flatMap(Int.init) ?? 4000
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let box = try await makeBox(store: try Store.open(directory: directory))
        let words = (0..<3000).map { index in
            let syllables = ["ka", "ro", "mi", "ten", "sol", "ver", "pa", "lu", "отч", "дог", "ин", "сче"]
            return syllables[index % 12] + syllables[index / 12 % 12] + syllables[index / 144 % 12] + "\(index % 7)"
        }
        var state: UInt64 = 42
        func random(_ limit: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(limit))
        }
        // Frequencies as in a language: small numbers occur much more often.
        func text(_ length: Int) -> String { (0..<length).map { _ in words[random(random(words.count) + 1)] }.joined(separator: " ") }
        var headers: [RemoteHeader] = []
        for index in 0..<count {
            headers.append(header("m\(index)", date: Double(1_000_000 + index * 60), subject: text(6) + (index % 97 == 0 ? " quarterly" : ""),
                                  from: .init(name: "Person \(index % 400)", email: "person\(index % 400)@example.com"), preview: text(25)))
        }
        for start in stride(from: 0, to: count, by: 1000) {
            try await box.page(Array(headers[start..<min(start + 1000, count)]))
        }
        // A third of the messages have bodies.
        let bodies = (0..<(count / 3)).map { _ in text(200) }
        try await box.store.write { db in
            for (index, body) in bodies.enumerated() {
                try db.execute(sql: "UPDATE message_fts SET body_text = ? WHERE rowid = ?", arguments: [body, index * 3 + 1])
            }
        }

        let quarterly = headers.filter { $0.subject.hasSuffix("quarterly") }.map(\.subject)
        #expect(try await subjects(box, "\"quarter\"*", ranked: count, recent: count) == Array(quarterly.reversed()))
        let person = SearchAddress(email: "person7@example.com", fields: [.from])
        #expect(try await subjects(box, "participants : \"person7 example com\"", address: person, ranked: 0, recent: count).count
            == headers.count { $0.from[0].email == person.email })

        let queries: [(String, String, SearchAddress?)] = [
            ("редкое слово", "\"quarterly\"*", nil), ("два слова", "\"karo\"* AND \"person7\"*", nil),
            ("адрес", "participants : \"person7 example com\"", person), ("две буквы", "\"ka\"*", nil),
            ("одна буква", "\"k\"*", nil), ("слово во всех письмах", "\"example\"*", nil),
        ]
        let clock = ContinuousClock()
        var people = 0
        let summary = try await clock.measure { people = try await box.store.correspondents(of: box.account).fetch().count }
        print("search \(count): люди: \(summary), \(people)")
        #expect(people == min(count, 400) + 1)
        for (name, expression, address) in queries {
            let query = box.store.searchCandidates(expression: expression, address: address, in: box.account)
            var times: [Duration] = []
            var found = 0
            for _ in 0..<7 { times.append(try await clock.measure { found = try await query.fetch().messages.count }) }
            let total = try await box.store.read {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message_fts WHERE message_fts MATCH ?", arguments: [expression]) ?? 0
            }
            print("search \(count): \(name): median \(times.sorted()[3]), first \(times[0]), \(found) of \(total)")
            #expect(found > 0)
            #expect(times.sorted()[3] < .seconds(1), "\(name)")
        }
    }
}
