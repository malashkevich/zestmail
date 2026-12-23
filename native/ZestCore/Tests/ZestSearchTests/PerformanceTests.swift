import Foundation
import Testing
import ZestCore
import ZestSearch

/// The plan's goal is suggestions faster than 50 ms on 50,000 messages. The limits are generous: tests usually
/// run in a debug build and alongside others. The numbers themselves are printed.
@Suite("performance on 50 000 messages", .serialized) struct PerformanceTests {
    private static let names = ["Anna", "Анна", "Boris", "Борис", "Clara", "Сара", "Dmitry", "Éva", "Victor", "Юлия"]
    private static let topics = ["Invoice", "Договор", "Meeting", "Отчёт", "Report", "Contract", "Launch", "Смета"]

    /// 20,000 people, 50,000 messages; identical on every run.
    static let messages: [SearchableMessage] = (0..<50_000).map { index in
        let person = index * 7919 % 20_000
        let other = EmailAddress(name: "\(names[person % 10]) Family\(person / 10)", email: "user\(person)@company\(person % 300).example")
        let owner = EmailAddress(name: "Me", email: "me@example.org")
        let isSent = index.isMultiple(of: 4)
        return SearchableMessage(
            id: RemoteMessageID("m\(index)"), threadID: RemoteThreadID("t\(index / 3)"),
            from: [isSent ? owner : other], to: [isSent ? other : owner],
            subject: "\(topics[index % 8]) №\(index) for project \(index % 977)",
            preview: "Добрый день, please find the \(topics[index / 8 % 8].lowercased()) attached, reference ref\(index % 5000)",
            date: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 600))
    }

    private func measure<T>(_ name: String, under limit: Duration, runs: Int = 5, _ body: () -> T) -> T {
        var result: T?
        let times = (0..<runs).map { _ in ContinuousClock().measure { result = body() } }.sorted()
        print("PERF \(name): \(times[runs / 2].formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 2))))")
        #expect(times[0] < limit, "\(name)")
        return result!
    }

    @Test func suggestions() {
        let messages = Self.messages
        let people = measure("build people", under: .seconds(20), runs: 1) { buildMailPeople(messages: messages, owner: "me@example.org") }
        #expect(people.count == 20_001)
        for query in ["a", "ann", "anna family19", "user1999@", "аннв", "no match", "борис fam"] {
            _ = measure("suggest «\(query)»", under: .milliseconds(1000)) { suggestMailPeople(people, query: query) }
        }
        for query in ["anna", "анна договор", "договор на поставку family199"] {
            _ = measure("search field «\(query)»", under: .milliseconds(1000)) { suggestSearchPeople(people, query: query) }
        }
        _ = measure("intent", under: .milliseconds(1000)) { detectMailIntent(people, query: "Anna Family199 invoice") }
    }

    @Test func queries() {
        let messages = Self.messages
        let index = measure("build index", under: .seconds(60), runs: 1) {
            var index = MailIndex(limit: 100_000)
            index.index(messages)
            return index
        }
        for terms in [["i"], ["inv"], ["invoice", "ref4"], ["дог", "anna"], ["nothing"]] {
            let hits = measure("index \(terms)", under: .seconds(1)) { index.search(terms: terms) }
            #expect(hits.count <= 500)
            _ = measure("rank \(hits.count) hits \(terms)", under: .seconds(3), runs: 3) { searchThreads(hits, terms: terms) }
        }
        let headers = measure("fold headers", under: .seconds(20), runs: 1) { messages.map(FoldedHeader.init) }
        let matcher = MailMatcher(terms: ["inv", "anna"])
        _ = measure("match folded headers", under: .seconds(3)) { headers.count(where: matcher.matches) }
    }
}
