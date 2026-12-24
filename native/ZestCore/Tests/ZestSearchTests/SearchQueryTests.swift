import Foundation
import Testing
import ZestCore
@testable import ZestSearch

private let ada = "ada@example.org"

@Suite("participant verification") struct ParticipantTests {
    let rows = [("Ada@Example.org", me, me), (me, ada, me), (me, me, ada), ("nada@example.org", me, me), (me, me, me)]
        .enumerated().map { index, row in
            SearchableMessage(id: RemoteMessageID("\(index + 1)"), from: [EmailAddress(email: row.0)],
                              to: [EmailAddress(email: row.1)], cc: [EmailAddress(email: row.2)],
                              subject: "Spring invoice", preview: "Contact " + ada, date: january(index + 1))
        }
    private func matching(_ role: ParticipantRole) -> [String] {
        rows.filter(ParticipantFilter(email: ada, role: role).matches).map(\.id.rawValue)
    }

    @Test("accepts only matching addresses")
    func anyRole() { #expect(matching(.with) == ["1", "2", "3"]) }

    @Test("restricts each direction even when the provider returns extra candidates")
    func eachRole() {
        #expect(matching(.from) == ["1"])
        #expect(matching(.to) == ["2"])
        #expect(matching(.cc) == ["3"])
    }

    @Test("combines separate fields with all query terms")
    func terms() {
        #expect(searchTerms("Ada, “invoice” ADA") == ["ada", "invoice"])
        #expect(searchTerms("a b c d e f g h i").count == 8)
        #expect(searchTerms(" ,;' ") == [])
    }
}

@Suite("search query") struct SearchQueryTests {
    let people = buildMailPeople(contacts: [SavedContact(name: "Sarah Spence", emails: ["sarah@example.org"])], owner: me)

    @Test func turnsALeadingNameIntoAFilter() {
        let query = SearchQuery("Сара Спенс Invoice #42", people: people)
        #expect(query.participant == ParticipantFilter(email: "sarah@example.org"))
        #expect(query.text == "Invoice #42")
        #expect(query.terms == ["invoice", "#42"])
        #expect(query.intent?.person.name == "Sarah Spence")
    }

    @Test func leavesTextAloneWhenLiteralOrAlreadyFiltered() {
        let literal = SearchQuery("Sarah Spence", people: people, literal: true)
        #expect(literal.participant == nil)
        #expect(literal.terms == ["sarah", "spence"])
        let filter = ParticipantFilter(email: ada, role: .cc)
        let filtered = SearchQuery("Sarah Spence", people: people, participant: filter)
        #expect(filtered.participant == filter)
        #expect(filtered.intent == nil)
        #expect(filtered.terms == ["sarah", "spence"])
    }

    // Without additions quotes are separators, operators are text.
    @Test func ignoresExtraSyntaxByDefault() {
        let query = SearchQuery("from:ada@example.org \"spring invoice\"")
        #expect(query.participant == nil)
        #expect(query.phrases == [])
        #expect(query.terms == ["from:ada@example.org", "spring", "invoice"])
    }

    @Test func readsOperatorsAndPhrasesWhenAsked() {
        let query = SearchQuery("late “spring invoice” TO:ada@example.org \"open", syntax: [.operators, .phrases])
        #expect(query.participant == ParticipantFilter(email: ada, role: .to))
        #expect(query.phrases == ["spring invoice"])
        #expect(query.terms == ["late", "spring", "invoice", "open"])
        let partial = SearchQuery("from:ada re:mark", syntax: .operators)
        #expect(partial.participant == nil)
        #expect(partial.terms == ["re:mark"])
        #expect(partial.conditions == [.init(.person(["ada"], .from))])
        #expect(SearchQuery("  ").isEmpty)
    }
}

@Suite("FTS5 expression") struct FullTextQueryTests {
    @Test(arguments: [
        ("inv ma", #""inv"* AND "ma"*"#),
        // FTS5 reserved words and characters don't become syntax.
        ("cats AND NOT dogs", #""cats"* AND "and"* AND "not"* AND "dogs"*"#),
        ("a* (b) ^c -d {e}:f", #""a"* AND "b"* AND "c"* AND "d"* AND "e"* AND "f"*"#),
        ("Отчёт Éva", #""отчет"* AND "eva"*"#),
        ("jean-luc", #""jean"* AND "luc"*"#),
        ("inv \"inv\" INV", #""inv"*"#),
    ])
    func expressions(_ input: String, _ expected: String) {
        #expect(FullTextQuery(SearchQuery(input)) == .match(expected))
    }

    @Test func distinguishesNoTermsFromNoWords() {
        #expect(FullTextQuery(SearchQuery("")) == .unconstrained)
        #expect(FullTextQuery(SearchQuery("!!!")) == .nothing)
    }

    @Test func addsParticipantAndPhrases() {
        #expect(FullTextQuery(SearchQuery("a+b@example.org invoice"))
            == .match(#""invoice"* AND participants : "a b example org""#))
        #expect(FullTextQuery(SearchQuery("\"Spring  invoice\"", syntax: .phrases))
            == .match(#""spring"* AND "invoice"* AND "spring invoice""#))
        #expect(FullTextQuery(terms: [], participant: ada) == .match(#"participants : "ada example org""#))
    }

    @Test func quotesAndWeights() {
        #expect(FullTextQuery.quote("a\"b") == #""a""b""#)
        #expect(FullTextQuery.rankExpression() == "bm25(message_fts, 5.0, 4.0, 1.0, 0.5)")
    }
}
