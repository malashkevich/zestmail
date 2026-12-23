import Foundation
import Testing
import ZestCore
@testable import ZestSearch

// Places where JavaScript and Swift strings behave differently. The expectations were checked against Node.

@Suite("text semantics") struct TextSemanticsTests {
    @Test(arguments: [
        ("Éva", "eva"), ("E\u{301}va", "eva"), ("ОТЧЁТ", "отчет"), ("Йод", "иод"), ("İstanbul", "istanbul"),
        ("ΟΔΟΣ ΣΑΣ", "οδος σας"), ("Straße", "straße"), ("Ångström \u{212B}", "angstrom a"), ("हिन्दी", "हनद"),
        ("한글", "\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}"), ("が", "か"), ("ﬁle", "ﬁle"), ("❤\u{FE0F}", "❤"), ("🎉 A", "🎉 a"),
    ])
    func folding(_ input: String, _ expected: String) {
        #expect(Array(SearchText.fold(input).unicodeScalars) == Array(expected.unicodeScalars))
    }

    @Test func finalSigma() {
        #expect(SearchText.lowercase("ΟΔΟΣ") == "οδος")
        #expect(SearchText.lowercase("ΣΑΣ'") == "σας'")
        #expect(SearchText.lowercase("Σ") == "σ")
    }

    @Test func tokensAreRunsOfLettersAndNumbers() {
        #expect(SearchText.tokens("Q4: a_b, ½ №5 会議の資料 x²") == ["q4", "a", "b", "½", "5", "会議の資料", "x²"])
        #expect(SearchText.tokens(String(repeating: "x", count: 150))[0].count == 100)
        #expect(SearchText.tokens(String(repeating: "x", count: 99) + "𝐀𝐀")[0].utf16.count == 99)
    }

    @Test func whitespaceFollowsJavaScript() {
        #expect(SearchText.trim("\u{FEFF}\u{A0} a \u{2003}") == "a")
        #expect(SearchText.trim("\u{85}a") == "\u{85}a")
        #expect(SearchText.trim("ae\u{301} ") == "ae\u{301}")
    }

    @Test func prefixesCompareScalarsNotGraphemes() {
        // "한".hasPrefix("하") is false in Swift: it is a different grapheme.
        let message = SearchableMessage(id: RemoteMessageID("1"), subject: "한글", date: .now)
        #expect(MailMatcher(terms: ["하"]).matches(message))
        var index = MailIndex()
        index.index([message])
        #expect(index.search(terms: ["하"]) == [message])
    }

    @Test func matchingStartsAtWordBoundaries() {
        let message = SearchableMessage(id: RemoteMessageID("1"), from: [EmailAddress(name: "Анна", email: "x@y.org")],
                                        subject: "Pre-invoice №42", date: .now)
        for (term, expected) in [("inv", true), ("voice", false), ("нна", false), ("ан", true), ("42", true),
                                 ("№42", true), ("y.or", true), ("(", false)] {
            #expect(MailMatcher(terms: [term]).matches(message) == expected, "\(term)")
        }
        #expect(!MailMatcher(terms: []).matches(message))
    }

    @Test func collationFollowsICU() {
        let sorted = ["b@x", "a10@x", "a9@x", "a.b@x", "a-b@x", "ab@x", "a_b@x", "é@x", "анна@x", "f@x", "e@x"]
            .sorted(by: AddressOrder.precedes)
        #expect(sorted == ["a_b@x", "a-b@x", "a.b@x", "a10@x", "a9@x", "ab@x", "b@x", "e@x", "é@x", "f@x", "анна@x"])
    }

    @Test(arguments: [("a@b.c", true), (" a@b.c ", true), ("a@b", false), ("a@.c", false), ("a@b.", false),
                      ("a@@b.c", false), ("@b.c", false), ("a b@c.d", false), ("<a@b.c>", false), ("a@b..c", true)])
    func emailSyntax(_ value: String, _ expected: Bool) { #expect(EmailSyntax.isEmail(value) == expected) }
}

@Suite("highlighting") struct SearchHighlightTests {
    private func marked(_ text: String, _ terms: String...) -> String {
        SearchHighlighter(terms: terms).parts(of: text).map { $0.isHit ? "[\($0.text)]" : $0.text }.joined()
    }

    @Test func marksWordStartsIgnoringAccents() {
        #expect(marked("Invoice for reinvoice", "inv") == "[Inv]oice for reinvoice")
        #expect(marked("Éva, eva и E\u{301}va", "ev") == "[Év]a, [ev]a и [E\u{301}v]a")
        #expect(marked("Отчёт за май", "отче", "маи") == "[Отчё]т за [май]")
        #expect(marked("cafe\u{301} x", "cafe") == "[cafe\u{301}] x")
        #expect(marked("nothing", "x") == "nothing")
        #expect(marked("plain") == "plain")
    }

    @Test func prefersTheLongestTermAndNeverOverlaps() {
        #expect(marked("invoice inv", "inv", "invoice") == "[invoice] [inv]")
        #expect(marked("a.b a.b", "a", "a.b") == "[a.b] [a.b]")
    }

    // A character outside the BMP must not shift the highlight.
    @Test func staysAlignedAfterEmoji() {
        #expect(marked("🎉 Party time", "party") == "🎉 [Party] time")
        #expect(SearchHighlighter(terms: ["party"]).utf16Ranges(in: "🎉 Party") == [NSRange(location: 3, length: 5)])
    }
}
