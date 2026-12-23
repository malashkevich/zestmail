import Foundation
import Testing
import ZestCore
@testable import ZestSearch


private func mail(_ id: String = "1", folder: String = "INBOX", version: String = "1", subject: String = "March invoice",
                  day: String = "2026-01-02", body: String? = nil) -> SearchableMessage {
    SearchableMessage(id: rowID(folder, version, id), mailboxIDs: [RemoteMailboxID(folder)], mailboxVersion: version,
                      from: [EmailAddress(name: "Éva", email: "eva@example.org")], cc: [EmailAddress(email: "a@example.org")],
                      subject: subject, preview: "Отчёт", bodyText: body, date: date(day))
}

@Suite("persistent local mail index") struct MailIndexTests {
    @Test("intersects prefixes across headers, preview and body with an exact participant")
    func prefixes() {
        var index = MailIndex()
        index.index([mail(body: "the forecast for Q4"), mail("2")])
        let terms = ["ev", "отч", "inv", "fore"]
        #expect(index.search(terms: terms, participant: "A@example.org") == [mail()])
        #expect(index.search(terms: terms, participant: "va@example.org") == [])
        #expect(index.search(terms: ["f"]) == [mail()])
        #expect(index.search(terms: ["!!!"]) == [])
        #expect(index.search(terms: [], participant: "eva@example.org").count == 2)
    }

    @Test("updates postings with new headers, preserving body hits until explicitly replaced")
    func updates() {
        var index = MailIndex()
        index.index([mail(body: "forecast")])
        index.index([mail(subject: "April")])
        #expect(index.search(terms: ["fore", "apr"]) == [mail(subject: "April")])
        #expect(index.search(terms: ["march"]) == [])
        index.index([mail(subject: "April", body: "")])
        #expect(index.search(terms: ["fore"]) == [])
    }

    @Test("isolates folders, versions, removals and sign out across accounts")
    func isolation() {
        var accounts = ["A": MailIndex(), "a": MailIndex()]
        let sent = mail(folder: "Sent", day: "2026-02-02"), fresh = mail(version: "2")
        accounts["A"]?.index([mail(), sent])
        accounts["a"]?.index([mail()])
        accounts["A"]?.index([fresh])
        #expect(accounts["A"]?.search(terms: []) == [sent, fresh])
        accounts["A"]?.remove([fresh.id])
        #expect(accounts["A"]?.search(terms: []) == [sent])
        accounts["A"] = nil
        #expect(accounts["a"]?.search(terms: []) == [mail()])
    }

    @Test("expires messages at the cache age limit and cannot resurrect stale body terms")
    func expiry() {
        var index = MailIndex()
        let start = Date(timeIntervalSince1970: 100), later = start.addingTimeInterval(MailIndex.defaultMaxAge)
        index.index([mail(body: "forecast")], now: start)
        #expect(index.search(terms: ["march"], now: later) == [])
        index.index([mail()], now: later)
        #expect(index.search(terms: ["forecast"], now: later) == [])
        #expect(index.search(terms: ["march"], now: later) == [mail()])
    }

    // From here on, things the original does not have.

    @Test func dropsTheOldestEntriesOverTheLimit() {
        var index = MailIndex(limit: 2)
        for (offset, id) in ["1", "2", "3"].enumerated() {
            index.index([mail(id)], now: Date(timeIntervalSince1970: Double(offset)))
        }
        #expect(index.count == 2)
        #expect(Set(index.search(terms: ["march"], now: Date(timeIntervalSince1970: 3)).map(\.id))
            == [mail("2").id, mail("3").id])
    }

    @Test func forgetsTheBodyWhenAnotherMessageTakesTheID() {
        var index = MailIndex()
        var first = mail(body: "forecast")
        first.rfcMessageID = "one"
        index.index([first])
        var second = mail()
        second.rfcMessageID = "two"
        index.index([second])
        #expect(index.search(terms: ["forecast"]) == [])
    }

    @Test func survivesCompaction() {
        var index = MailIndex()
        let messages = (0..<1500).map { mail("\($0)", subject: "Report n\($0)") }
        index.index(messages)
        for round in 0..<3 { index.index(messages.map { var copy = $0; copy.isFlagged = round.isMultiple(of: 2); return copy }) }
        #expect(index.count == 1500)
        #expect(index.search(terms: ["n1499"]).map(number) == ["1499"])
        #expect(index.search(terms: ["n1499"], participant: "a@example.org").first?.isFlagged == true)
        #expect(index.search(terms: ["report"]).count == 500)
    }
}
