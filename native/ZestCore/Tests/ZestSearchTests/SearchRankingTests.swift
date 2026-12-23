import Foundation
import Testing
import ZestCore
@testable import ZestSearch


private func message(_ id: Int, _ subject: String = "March report", _ preview: String = "",
                     folder: String = "INBOX") -> SearchableMessage {
    SearchableMessage(id: rowID(folder, nil, "\(id)"), from: [EmailAddress(email: "sender\(id)@example.org")],
                      to: [EmailAddress(email: me)], subject: subject, preview: preview, date: january(id))
}

private func first(_ messages: [SearchableMessage], _ context: SearchRankingContext = .init(),
                   _ terms: [String] = ["report"]) -> SearchableMessage? {
    searchThreads(messages, terms: terms, context: context).first?.message
}

@Suite("BM25F over available messages") struct SearchRankingTests {
    @Test("weights the subject and normalizes long fields")
    func fieldWeights() {
        let short = message(1)
        let long = message(2, "report about progress in the latest iteration")
        let body = message(3, "March", "report")
        #expect(first([long, short, body]) == short)
        #expect(first([long, body]) == long)
    }

    @Test("saturates repeated terms and gives more weight to rare terms")
    func saturation() {
        let rare = message(1, "Rare issue")
        let frequent = message(2, "issue", String(repeating: "common ", count: 100))
        let single = message(3, "issue", "common")
        #expect(first([frequent, single], .init(), ["common"]) == frequent)
        #expect(first([frequent, single, rare, message(4, "common issue")], .init(), ["common", "rare"]) == rare)
        #expect(number(first([frequent, message(5, "common")], .init(), ["common"])) == "5")
    }
}

@Suite("personalized search") struct PersonalizedSearchTests {
    let friend = message(1)
    let bulk = message(2)
    let now = Date()

    private func sent(_ date: Date, to recipient: SearchableMessage) -> SearchableMessage {
        SearchableMessage(id: RemoteMessageID("sent"), from: [EmailAddress(email: me)], to: recipient.from, date: date)
    }

    private func history(_ rows: [SearchableMessage]) -> SearchRankingContext {
        let messages = [friend] + Array(repeating: bulk, count: 100) + rows
        return SearchRankingContext(people: buildMailPeople(messages: messages, owner: me), now: now)
    }

    @Test("ignores inbound volume but rewards active correspondence")
    func correspondence() {
        #expect(first([friend, bulk], history([])) == bulk)
        #expect(first([friend, bulk], history([sent(now, to: friend)])) == friend)
        #expect(first([friend, bulk], history([sent(now, to: friend), sent(date("2000-01-01"), to: bulk)])) == friend)
        #expect(first([friend, bulk], history([sent(now, to: friend), sent(now, to: friend), sent(now, to: bulk)])) == friend)
    }

    @Test("uses explicit choices without overwhelming exact matches and bypasses ranking for Newest")
    func selections() {
        let context = SearchRankingContext(selections: [friend.from[0].email: 1_000_000_000])
        #expect(first([friend, bulk], context) == friend)
        #expect(number(first([friend, message(2, "Report")], context)) == "2")
        #expect(searchThreads([friend, bulk], terms: ["report"], order: .newest, context: context).first?.message == bulk)
    }

    @Test("ranks semantic matches by physical message key and caps their influence")
    func semantic() {
        let related = message(1, "status")
        var copy = message(1, "status", folder: "Other")
        copy.date = bulk.date
        let context = SearchRankingContext(semantic: [related.id: 999])
        #expect(first([copy, related], context) == related)
        #expect(first([related, bulk], context) == bulk)
    }
}
