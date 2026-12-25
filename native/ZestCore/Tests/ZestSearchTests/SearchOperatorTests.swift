import Foundation
import Testing
import ZestCore
@testable import ZestSearch

/// Wednesday, 14 October 2026, 15:30 in Paris.
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Paris")!
    calendar.locale = Locale(identifier: "en_US")
    return calendar
}()
private func moment(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}
private let now = moment(2026, 10, 14, 15, 30)

private func query(_ text: String, participant: ParticipantFilter? = nil) -> SearchQuery {
    SearchQuery(text, participant: participant, syntax: [.phrases, .operators], me: "me@example.com", now: now, calendar: calendar)
}
private func condition(_ text: String) -> SearchCondition? {
    let conditions = query(text).conditions
    return conditions.count == 1 ? conditions[0] : nil
}

@Suite("search operators") struct SearchOperatorTests {
    @Test(arguments: [
        ("from:ann", SearchCondition(.person(["ann"], .from))),
        ("FROM:Ann", SearchCondition(.person(["Ann"], .from))),
        ("to:\"Ann Lee\"", SearchCondition(.person(["Ann Lee"], .to))),
        ("cc:ann,bob@", SearchCondition(.person(["ann", "bob@"], .cc))),
        ("with:@example.com", SearchCondition(.person(["@example.com"], .with))),
        ("-from:ann@example.com", SearchCondition(.person(["ann@example.com"], .from), isNegated: true)),
        // A message has one sender, so either of them.
        ("from:ann from:bob from:ann", SearchCondition(.person(["ann", "bob"], .from))),
        ("subject:invoice", SearchCondition(.subject("invoice"))),
        ("subject:\"spring invoice\"", SearchCondition(.subject("spring invoice"))),
        ("subject:(spring invoice)", SearchCondition(.subject("spring invoice"))),
        ("has:attachment", SearchCondition(.hasAttachment)),
        ("-has:attachments", SearchCondition(.hasAttachment, isNegated: true)),
        ("is:unread", SearchCondition(.isUnread)),
        ("is:read", SearchCondition(.isUnread, isNegated: true)),
        ("-is:read", SearchCondition(.isUnread)),
        ("is:starred", SearchCondition(.isFlagged)),
        ("is:flagged", SearchCondition(.isFlagged)),
        ("is:vip", SearchCondition(.local(.vip))),
        ("-is:newsletter", SearchCondition(.local(.mailingList), isNegated: true)),
        ("has:invitation", SearchCondition(.local(.invitation))),
        ("filename:pdf", SearchCondition(.filename("pdf"))),
        ("filename:\"Q4 report.pdf\"", SearchCondition(.filename("Q4 report.pdf"))),
        ("-draft", SearchCondition(.text("draft"), isNegated: true)),
        ("-\"spring invoice\"", SearchCondition(.text("spring invoice"), isNegated: true)),
    ])
    func conditions(_ text: String, _ expected: SearchCondition) {
        #expect(condition(text) == expected)
        #expect(query(text).terms.isEmpty && query(text).participant == nil && !query(text).isEmpty)
    }

    @Test func combined() {
        let found = query("budget from:ann to:me -to:bob \"next year\" is:unread -draft in:Work -label:\"Old mail\"")
        #expect(found.text == "budget \"next year\"")
        #expect(found.terms == ["budget", "next", "year"])
        #expect(found.phrases == ["next year"])
        #expect(found.participant == ParticipantFilter(email: "me@example.com", role: .to))
        #expect(found.conditions == [.init(.person(["ann"], .from)), .init(.person(["bob"], .to), isNegated: true), .init(.isUnread), .init(.text("draft"), isNegated: true)])
        #expect(found.containers.map(\.name) == ["Work", "Old mail"])
        #expect(found.containers.map(\.isNegated) == [false, true])
        #expect(found.operators.count == 7)
        #expect(found.highlightTerms == ["budget", "next", "year", "ann"])
    }

    /// One whole address is an exact filter; with a filter already there, or two addresses, it is a condition.
    @Test func wholeAddresses() {
        #expect(query("from:ann@example.com").participant == ParticipantFilter(email: "ann@example.com", role: .from))
        #expect(query("from:ann@example.com").conditions.isEmpty)
        #expect(query("from:ann@example.com from:bob@example.com").conditions == [.init(.person(["ann@example.com", "bob@example.com"], .from))])
        let chosen = ParticipantFilter(email: "bob@example.com")
        #expect(query("to:ann@example.com", participant: chosen).participant == chosen)
        #expect(query("to:ann@example.com", participant: chosen).conditions == [.init(.person(["ann@example.com"], .to))])
    }

    @Test(arguments: ["re:mark", "https://example.com/from:ann", "follow-up", "a - b", "--> x", "10:30", "\"from:ann is:unread\"", "frommage:x"])
    func ordinaryText(_ text: String) {
        #expect(query(text).operators.isEmpty)
        #expect(query(text).text == text)
    }

    /// While a value is being typed, the operator is neither a condition nor text.
    @Test(arguments: ["from:", "is:un", "before:2026-", "before:soon", "on:2026-02-30", "has:x", "subject:\"", "in:", "-from:"])
    func unfinished(_ text: String) {
        let found = query("invoice " + text)
        #expect(found.terms == ["invoice"])
        #expect(found.conditions.isEmpty && found.containers.isEmpty)
        #expect(found.operators.map(\.meaning) == [.unfinished])
        #expect(query(text).isEmpty)
    }

    @Test func removal() throws {
        let text = "budget from:\"Ann Lee\"  is:unread next"
        let operators = query(text).operators
        #expect(operators.map(\.value) == ["Ann Lee", "unread"])
        #expect(SearchQuery.removing(try #require(operators.first), from: text) == "budget is:unread next")
        #expect(SearchQuery.removing(try #require(operators.last), from: text) == "budget from:\"Ann Lee\" next")
    }

    @Test func offWithoutTheSyntax() {
        let plain = SearchQuery("from:ann -draft")
        #expect(plain.operators.isEmpty && plain.conditions.isEmpty)
        #expect(plain.terms == ["from:ann", "-draft"])
        #expect(SearchQuery("from:ann -draft", literal: true, syntax: .operators).conditions.isEmpty)
    }

    // MARK: - Dates

    @Test(arguments: [
        ("before:2026-03-14", nil, moment(2026, 3, 14)),
        ("after:2026/3/14", moment(2026, 3, 14), nil),
        ("since:14.03.2026", moment(2026, 3, 14), nil),
        ("after:3/4/2026", moment(2026, 3, 4), nil),
        ("after:25/12/2025", moment(2025, 12, 25), nil),
        ("on:2026-03-14", moment(2026, 3, 14), moment(2026, 3, 15)),
        // The clocks change on this day.
        ("on:2026-03-29", moment(2026, 3, 29), moment(2026, 3, 30)),
        ("on:2026-03", moment(2026, 3, 1), moment(2026, 4, 1)),
        ("on:2025", moment(2025, 1, 1), moment(2026, 1, 1)),
        ("before:2026", nil, moment(2026, 1, 1)),
        ("on:today", moment(2026, 10, 14), moment(2026, 10, 15)),
        ("on:yesterday", moment(2026, 10, 13), moment(2026, 10, 14)),
        ("on:monday", moment(2026, 10, 12), moment(2026, 10, 13)),
        ("on:wed", moment(2026, 10, 14), moment(2026, 10, 15)),
        ("on:thursday", moment(2026, 10, 8), moment(2026, 10, 9)),
        ("on:march", moment(2026, 3, 1), moment(2026, 4, 1)),
        ("on:december", moment(2025, 12, 1), moment(2026, 1, 1)),
        ("older_than:7d", nil, moment(2026, 10, 7)),
        ("newer_than:2w", moment(2026, 9, 30), nil),
        ("newer_than:3m", moment(2026, 7, 14), nil),
        ("older_than:1y", nil, moment(2025, 10, 14)),
    ] as [(String, Date?, Date?)])
    func dates(_ text: String, _ from: Date?, _ until: Date?) {
        #expect(condition(text) == SearchCondition(.date(from: from, until: until)))
    }

    /// Where the day is written first.
    @Test func dayFirst() {
        var british = calendar
        british.locale = Locale(identifier: "en_GB")
        #expect(SearchDates(now: now, calendar: british).period("3/4/2026")?.start == moment(2026, 4, 3))
    }

    // MARK: - Index

    @Test func indexExpression() {
        #expect(FullTextQuery(query("budget subject:spring from:\"Ann Lee\",bob is:unread"))
            == .match(#""budget"* AND (participants : "ann lee"* OR participants : "bob"*) AND subject : "spring"*"#)
            || FullTextQuery(query("budget subject:spring from:\"Ann Lee\",bob is:unread"))
            == .match(#""budget"* AND subject : "spring"* AND (participants : "ann lee"* OR participants : "bob"*)"#))
        #expect(FullTextQuery(query("is:unread")) == .unconstrained)
        #expect(FullTextQuery(query("-subject:x -y")) == .unconstrained)
        #expect(FullTextQuery(query("from:山")) == .unconstrained)
        #expect(FullTextQuery(query("!!! is:unread")) == .nothing)
    }

    // MARK: - Containers

    private let containers = [
        SearchContainer(id: 1, title: "Inbox", path: "INBOX", role: .inbox), SearchContainer(id: 2, title: "Junk", path: "Spam", role: .junk),
        SearchContainer(id: 3, title: "Work", path: "Work"), SearchContainer(id: 4, title: "Projects", path: "Work/Projects"),
        SearchContainer(id: 5, title: "Старые письма", path: "Старые письма"), SearchContainer(id: 6, title: "Workshop", path: "Workshop"),
    ]

    @Test(arguments: [("inbox", 1), ("spam", 2), ("junk", 2), ("work", 3), ("WORK/projects", 4), ("work-projects", 4), ("proj", 4),
                      ("старые-письма", 5), ("workso", nil), ("works", 6), ("wor", nil), ("sent", nil), ("", nil)] as [(String, Int?)])
    func containerNames(_ name: String, _ expected: Int?) {
        #expect(SearchContainer.find(name, in: containers)?.id == expected)
    }

    @Test func containerValuesReadBack() {
        for container in containers {
            let name = query("in:" + container.operatorValue).containers.first?.name ?? ""
            #expect(SearchContainer.find(name, in: containers) == container)
        }
    }

    // MARK: - Completions

    @Test func completions() {
        let people = buildMailPeople(contacts: [SavedContact(name: "Sarah Spence", emails: ["sarah@example.org"])], owner: me)
        func offered(_ text: String) -> [String] {
            completeSearch(text, people: people, containers: containers.map { ($0.operatorValue, $0.title) }).map(\.insertion)
        }
        #expect(offered("fr") == ["from:"])
        #expect(offered("budget -fr") == ["-from:"])
        #expect(offered("is:") == ["is:unread", "is:read", "is:starred", "is:vip", "is:newsletter"])
        #expect(offered("is:un") == ["is:unread"])
        #expect(offered("is:unread") == [])
        #expect(offered("in:wo") == ["in:Work", "in:Work/Projects", "in:Workshop"])
        #expect(offered("in:proj") == ["in:Work/Projects"])
        #expect(offered("in:стар") == ["in:\"Старые письма\""])
        #expect(offered("from:sar") == ["from:sarah@example.org"])
        #expect(offered("from:bob,sar") == ["from:bob,sarah@example.org"])
        #expect(offered("budget ") == [] && offered("") == [] && offered("b") == [] && offered("\"fr") == [])
        #expect(completeSearch("budget is:un").first?.text == "budget is:unread ")
        #expect(completeSearch("budget fr").first?.text == "budget from:")
    }
}
