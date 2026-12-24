import Testing
@testable import ZestCore

@Suite struct ListHeadersTests {
    private func read(_ lines: [String: [String]]) -> ListHeaders { ListHeaders { lines[$0] ?? [] } }

    @Test func aListIsKnownByAnyOfItsFields() {
        let full = read(["List-Id": ["\"Zest (weekly)\" <Letter.Weekly.example>"], "List-Unsubscribe": ["<mailto:a@b.example>, <https://b.example/u>"]])
        #expect(full == ListHeaders(listID: "letter.weekly.example", offersUnsubscribe: true, isBulk: true))
        #expect(read(["List-Unsubscribe": ["<HTTPS://b.example/u>"]]) == ListHeaders(offersUnsubscribe: true, isBulk: true))
        #expect(read(["List-Id": ["team.example.com"]]) == ListHeaders(listID: "team.example.com", isBulk: true))
        #expect(read(["Precedence": [" Bulk "]]).isBulk && read(["Precedence": ["list"]]).isBulk && read(["Precedence": ["junk"]]).isBulk)
    }

    @Test func ordinaryMailAndAnswersAreNot() {
        #expect(read([:]) == ListHeaders())
        #expect(!read(["Precedence": ["first-class"]]).isBulk)
        // An out-of-office answer is marked as bulk, so that nobody answers it.
        #expect(!read(["Precedence": ["bulk"], "Auto-Submitted": ["auto-replied (vacation)"]]).isBulk)
        #expect(read(["Precedence": ["bulk"], "Auto-Submitted": ["auto-generated"]]).isBulk)
    }

    @Test func aLinkNobodyCanUseIsNoOffer() {
        #expect(!read(["List-Unsubscribe": ["NO"]]).offersUnsubscribe)
        #expect(!read(["List-Unsubscribe": ["<ftp://b.example/u>"]]).offersUnsubscribe)
        #expect(read(["List-Id": [" (nothing) "]]).listID == nil)
    }
}
