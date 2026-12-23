import Foundation
import Testing
import ZestCore
@testable import ZestSearch


private func row(_ subject: String, _ preview: String = "", id: String? = nil) -> SearchableMessage {
    SearchableMessage(id: RemoteMessageID(id ?? subject), from: [EmailAddress(email: "x@example.org")],
                      subject: subject, preview: preview, date: date("2026-01-01"))
}

@Suite("related mail") struct RelatedMailTests {
    @Test("retrieves related concepts across languages and preserves restrictive modifiers")
    func concepts() {
        let bill = row("Invoice 324")
        let rows = [bill, row("Payment 324"), row("Billing 325"), row("Meeting 324")]
        #expect(relatedMail(rows, terms: ["payment", "324"]).map(\.id) == [bill.id])
        #expect(relatedMail(rows, terms: ["оплата", "324"]).count == 2)
        #expect(relatedMail(rows, terms: ["unknown"]) == [])
        #expect(relatedMail(rows, terms: ["meeting", "invoice"]) == [])
        #expect(relatedMail(rows, terms: ["payment@example.org"]) == [])
    }

    @Test("prefers subject similarity over preview and skips direct matches")
    func subjectFirst() throws {
        let subject = row("Agreement"), preview = row("FYI", "contract")
        let scores = relatedMail([subject, preview, row("Договор")], terms: ["договор"])
        try #require(scores.map(\.id) == [subject.id, preview.id])
        #expect(scores[0].score > scores[1].score)
    }

    @Test("learns local subject context outside the vocabulary without counting quoted replies as evidence")
    func context() {
        let sources = ["Alpha", "Delta", "Omega"].map { row("Launch Mercury migration " + $0) }
        let related = row("Mercury migration")
        var rows = sources + [related, row("Mercury orbit"), row("Meeting notes"), row("Misc"), row("Planning")]
        #expect(relatedMail(rows, terms: ["launch"]).map(\.id) == [related.id])
        rows[2] = row("Re: Launch Mercury migration Alpha")
        #expect(relatedMail(rows, terms: ["launch"]) == [])
    }

    @Test("keeps every matching conversation subject even when reply previews diverge")
    func conversation() {
        let sources = (0..<10).map {
            row("Re: Project Scope Discussion",
                $0 % 2 == 1 ? "Meeting scheduled, invoice sent for payment and signature" : "", id: "\($0)")
        }
        #expect(relatedMail(sources, terms: ["обсуждение"]).count == 10)
    }
}
