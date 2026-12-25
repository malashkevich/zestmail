import Foundation
import GRDB
import Testing
import ZestCore
@testable import ZestStore

private let modes: [ContainerKind] = [.labels, .folders]
private let shop = EmailAddress(name: "Shop", email: "news@shop.example")

@Suite struct Splits {
    private func id(_ number: Int64) -> SplitID { SplitID(rawValue: number) }

    private func rule(_ number: Int64, _ conditions: SearchCondition..., text: String? = nil, keepsInMain: Bool = false) -> SplitRule {
        SplitRule(id: id(number), match: SearchMatch(expression: text, limits: SearchLimits(conditions: conditions)), keepsInMain: keepsInMain)
    }

    private func from(_ name: String) -> SearchCondition { SearchCondition(.person([name], .from)) }

    /// The subjects in the main tab, then in every split.
    private func subjects(_ box: Box, _ rules: [SplitRule]) async throws -> [[String]] {
        let tabs = try await box.store.inboxTabs(in: box["inbox"], of: box.account, rules: rules).fetch()
        var result: [[String]] = []
        for tab in [tabs.main] + rules.map({ tabs.splits[$0.id] ?? InboxTab() }) {
            result.append(try await box.store.messages(tab.messages, in: box["inbox"]).fetch().map(\.subject))
        }
        return result
    }

    @Test func splitsAreKeptInOrder() async throws {
        let box = try await makeBox(), store = box.store, account = box.account
        let other = try await makeBox(store: store, email: "second@example.com")
        let first = try await store.addSplit(InboxSplit(name: "First", query: "from:ann", icon: "star", color: 2, keepsInMain: true, notifies: false), account: account)
        let second = try await store.addSplit(InboxSplit(name: "Second", query: "is:unread"), account: account)
        let third = try await store.addSplit(InboxSplit(name: "Third", query: "zebra"), account: account)
        let foreign = try await store.addSplit(InboxSplit(name: "Foreign", query: "x"), account: other.account)
        #expect(try await store.splits(of: account).fetch().first
            == InboxSplit(id: first, name: "First", query: "from:ann", icon: "star", color: 2, keepsInMain: true, notifies: false))
        // An unknown one changes nothing, the forgotten one stays after the rest.
        try await store.orderSplits([third, foreign, first], account: account)
        #expect(try await store.splits(of: account).fetch().map(\.id) == [third, first, second])
        try await store.updateSplit(InboxSplit(id: second, name: "Renamed", query: "is:read"), account: account)
        try await store.updateSplit(InboxSplit(id: foreign, name: "Stolen", query: "is:read"), account: account)
        try await store.removeSplit(foreign, account: account)
        try await store.removeSplit(third, account: account)
        #expect(try await store.splits(of: account).fetch().map(\.name) == ["First", "Renamed"])
        #expect(try await store.splits(of: other.account).fetch().map(\.name) == ["Foreign"])
    }

    /// Nothing shows twice and nothing is lost; the first rule wins; a conversation is never torn apart.
    @Test(arguments: modes) func tabsPartitionTheInbox(_ kind: ContainerKind) async throws {
        let box = try await makeBox(kind)
        try await box.page([
            header("1", date: 6, subject: "Sale", read: false, from: shop),
            header("2", date: 5, subject: "Plain", read: false),
            header("3", date: 4, subject: "Question", read: false, rfc: "q@x", thread: "t"),
            header("4", date: 3, subject: "Sale report"),
        ])
        try await box.changes([header("5", date: 7, subject: "Re: Question", rfc: "a@x", refs: ["q@x"], thread: "t", from: shop),
                               header("6", in: ["archive"], date: 8, subject: "Sale archived", from: shop)])
        let rules = [rule(1, from("shop")), rule(2, text: "\"sale\"*")]
        #expect(try await subjects(box, rules) == [["Plain"], ["Re: Question", "Sale", "Question"], ["Sale report"]])
        #expect(try await subjects(box, rules.reversed()) == [["Plain"], ["Sale", "Sale report"], ["Re: Question", "Question"]])
        #expect(try await subjects(box, []) == [["Re: Question", "Sale", "Plain", "Question", "Sale report"]])
        #expect(try await subjects(box, [rule(1, from("shop"), keepsInMain: true), rule(2, text: "\"sale\"*")])
            == [["Re: Question", "Sale", "Plain", "Question"], ["Re: Question", "Sale", "Question"], ["Sale report"]])
        // A query that cannot match takes nothing.
        let impossible = try await subjects(box, [SplitRule(id: id(9), match: nil)])
        #expect(impossible[0].count == 5 && impossible[1].isEmpty)

        let tabs = try await box.store.inboxTabs(in: box["inbox"], of: box.account, rules: rules).fetch()
        #expect(tabs.main.unread.count == 1 && tabs.splits[id(1)]?.unread.count == 2 && tabs.splits[id(2)]?.unread.isEmpty == true)
        #expect(tabs.split(of: tabs.splits[id(2)]!.messages) == id(2) && tabs.split(of: tabs.main.messages) == nil)
        let match = try #require(rules[0].match)
        #expect(try await box.store.conversationCount(of: match, in: box["inbox"], of: box.account).fetch() == 2)
    }

    @Test func localMarksAreFound() async throws {
        let box = try await makeBox()
        var list = header("1", date: 3, subject: "Digest", from: shop)
        list.list = ListHeaders(listID: "digest.shop.example", offersUnsubscribe: true, isBulk: true)
        try await box.page([list, header("2", date: 2, subject: "From Ann"), header("3", date: 1, subject: "Meeting", from: .init(email: "bob@example.com"))])
        try await box.store.setVIP("Ann@example.com", true, account: box.account)
        let meeting = try await box.store.localIDs([.init("3")], account: box.account)[0]
        try await box.store.write { db in try db.execute(sql: "UPDATE message SET has_invitation = 1 WHERE id = ?", arguments: [meeting]) }
        let rules = [rule(1, SearchCondition(.local(.mailingList))), rule(2, SearchCondition(.local(.vip))), rule(3, SearchCondition(.local(.invitation)))]
        #expect(try await subjects(box, rules) == [[], ["Digest"], ["From Ann"], ["Meeting"]])
        #expect(try await subjects(box, [rule(1, SearchCondition(.local(.vip), isNegated: true))]) == [["From Ann"], ["Digest", "Meeting"]])
        // The search field finds the same, and notices a new VIP.
        let query = box.store.searchCandidates(expression: nil, in: box.account, limits: SearchLimits(conditions: [SearchCondition(.local(.vip))]))
        #expect(try await query.fetch().messages.map(\.row.subject) == ["From Ann"])
        async let both = firstValue(query) { $0.messages.count == 2 }
        try await box.store.setVIP("bob@example.com", true, account: box.account)
        #expect(try await both.messages.map(\.row.subject) == ["From Ann", "Meeting"])
    }

    /// What waits in the Screener is in no tab.
    @Test func screenedMailIsNowhere() async throws {
        let box = try await makeBox()
        try await box.page([header("1", date: 1000, subject: "Known")])
        try await box.store.setScreening(true, account: box.account)
        try await box.changes([header("2", date: Date().timeIntervalSince1970 + 60, subject: "Stranger", read: false, from: shop)])
        #expect(try await box.store.screenedSenders(of: box.account).fetch().count == 1)
        #expect(try await subjects(box, [rule(1, from("shop"))]) == [["Known"], []])
    }

    @Test func tabsFollowChanges() async throws {
        let box = try await makeBox()
        try await box.page([header("1", date: 1, subject: "Plain", read: false)])
        let query = box.store.inboxTabs(in: box["inbox"], of: box.account, rules: [rule(1, from("shop")), rule(2, text: "body_text : \"zebra\"*")])
        // One subscription: otherwise the first read would be tested rather than the observation.
        var values = query.values.makeAsyncIterator()
        func next(_ matches: (InboxTabs) -> Bool) async throws -> InboxTabs {
            while let value = try await values.next() { if matches(value) { return value } }
            throw TimedOut()
        }
        _ = try await next { $0.main.unread.count == 1 }
        try await box.changes([header("2", date: 2, subject: "Sale", read: false, from: shop)])
        _ = try await next { $0.splits[id(1)]?.unread.count == 1 }
        try await box.changes([header("2", date: 2, subject: "Sale", read: true, from: shop)])
        _ = try await next { $0.splits[id(1)]?.unread.isEmpty == true && $0.splits[id(1)]?.messages.count == 1 }
        // The text of a message is loaded later than its header.
        let plain = try await box.store.localIDs([.init("1")], account: box.account)[0]
        try await box.store.saveBody(raw: Data(), content: BodyContent(html: nil, text: "zebra", searchText: "zebra", preview: "zebra", parts: []),
                                     message: plain, account: box.account)
        _ = try await next { $0.splits[id(2)]?.messages == [plain] && $0.main.messages.isEmpty }
        try await box.changes([header("2", in: ["archive"], date: 2, subject: "Sale", from: shop)])
        _ = try await next { $0.splits[id(1)]?.messages.isEmpty == true }
    }

    /// Ten thousand messages in Inbox; more with ZEST_SPLIT_MESSAGES=50000.
    @Test(.timeLimit(.minutes(5))) func largeInboxIsFast() async throws {
        let count = ProcessInfo.processInfo.environment["ZEST_SPLIT_MESSAGES"].flatMap(Int.init) ?? 10_000
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let box = try await makeBox(store: try Store.open(directory: directory))
        for start in stride(from: 0, to: count, by: 1000) {
            try await box.page((start..<min(start + 1000, count)).map { index in
                var item = header("m\(index)", date: Double(1_000_000 + index * 60), subject: "Subject \(index % 50 == 0 ? "invoice" : "words") \(index)",
                                  read: index % 5 != 0, thread: "t\(index / 2)",
                                  from: .init(name: "Person \(index % 400)", email: "person\(index % 400)@\(index % 7 == 0 ? "team.example" : "mail.example")"),
                                  preview: "Some words of the message number \(index) that make the row as long as usual")
                if index % 3 == 0 { item.list = ListHeaders(listID: "list\(index % 90).example", offersUnsubscribe: true, isBulk: true) }
                return item
            })
        }
        for person in 0..<5 { try await box.store.setVIP("person\(person)@mail.example", true, account: box.account) }
        let rules = [rule(1, SearchCondition(.local(.vip))), rule(2, SearchCondition(.local(.mailingList))),
                     rule(3, from("team.example"), text: "participants : \"team example\"*"), rule(4, text: "\"invoice\"*"),
                     rule(5, SearchCondition(.person(["person7", "nobody"], .from), isNegated: true), SearchCondition(.isUnread))]
        let clock = ContinuousClock()
        func median(_ work: () async throws -> Void) async throws -> Duration {
            var times: [Duration] = []
            for _ in 0..<5 { let start = clock.now; try await work(); times.append(clock.now - start) }
            return times.sorted()[2]
        }
        let query = box.store.inboxTabs(in: box["inbox"], of: box.account, rules: rules)
        var tabs = InboxTabs()
        let all = try await median { tabs = try await query.fetch() }
        #expect(tabs.main.messages.count + tabs.splits.values.reduce(0) { $0 + $1.messages.count } == count)
        #expect(tabs.splits.values.allSatisfy { !$0.messages.isEmpty })
        let none = try await median { _ = try await box.store.inboxTabs(in: box["inbox"], of: box.account, rules: []).fetch() }
        let part = Array(tabs.main.messages.prefix(2000))
        var shown = 0
        let rows = try await median { shown = try await box.store.messages(part, in: box["inbox"]).fetch().count }
        #expect(shown == part.count)
        print("splits \(count): \(rules.count) rules \(all), without rules \(none), \(part.count) rows of a tab \(rows)")
        for item in rules {
            print("splits \(count): rule \(item.id.rawValue): \(try await median { _ = try await box.store.inboxTabs(in: box["inbox"], of: box.account, rules: [item]).fetch() })")
        }
        #expect(all < .seconds(1))
    }
}
