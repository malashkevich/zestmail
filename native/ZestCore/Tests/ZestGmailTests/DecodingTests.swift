import ZestCore
import Foundation
import Testing
@testable import ZestGmail

@Suite struct EncodedWordTests {
    @Test(arguments: [
        ("=?UTF-8?B?0JjQstCw0L0g0J/QtdGC0YDQvtCy?=", "Иван Петров"),
        ("=?utf-8?q?caf=C3=A9_au_lait?=", "café au lait"),
        ("=?ISO-8859-1?Q?Andr=E9?=", "André"),
        ("=?KOI8-R?B?8NLJ18XULCDNydI=?=", "Привет, мир"),
        // The space between words is dropped
        ("=?UTF-8?Q?a?= =?UTF-8?Q?b?=", "ab"),
        // A multibyte character is split between two words
        ("=?UTF-8?B?0J7Qu9E=?= =?UTF-8?B?jNCz0LA=?=", "Ольга"),
        // Ordinary text around a word is kept
        ("Re: =?UTF-8?B?0J7Qu9GM0LPQsA==?= — ok", "Re: Ольга — ok"),
        // RFC 2231: the language after the asterisk
        ("=?UTF-8*ru?Q?=D0=94?=", "Д"),
        // Already decoded by Gmail: unchanged
        ("Договор № 42", "Договор № 42"),
        // A broken word stays as is
        ("=?UTF-8?X?abc?=", "=?UTF-8?X?abc?="),
    ])
    func decode(input: String, expected: String) {
        #expect(EncodedWords.decode(input) == expected)
    }

    @Test func headerTextUnfolds() {
        #expect(HeaderText.decode("Long\r\n subject") == "Long subject")
    }

    @Test func messageIDs() {
        #expect(HeaderText.messageIDs("<a@b>\r\n\t<c@d> junk") == ["a@b", "c@d"])
        #expect(HeaderText.messageIDs("bare@id") == ["bare@id"])
    }
}

@Suite struct AddressParserTests {
    @Test func quotedNameWithCommaAndEscapes() {
        #expect(AddressParser.parse(#""Doe, John \"JD\"" <john@example.com>, jane@example.com"#) == [
            EmailAddress(name: #"Doe, John "JD""#, email: "john@example.com"),
            EmailAddress(email: "jane@example.com"),
        ])
    }

    @Test func encodedWordNames() {
        #expect(AddressParser.parse("=?UTF-8?B?0JjQstCw0L0g0J/QtdGC0YDQvtCy?= <ivan@example.ru>") ==
            [EmailAddress(name: "Иван Петров", email: "ivan@example.ru")])
        // An encoded word inside quotes (violates the RFC but occurs)
        #expect(AddressParser.parse(#""=?UTF-8?Q?Jos=C3=A9?=" <jose@example.es>"#) ==
            [EmailAddress(name: "José", email: "jose@example.es")])
    }

    @Test func alreadyDecodedNameWithCommaWithoutQuotes() {
        #expect(AddressParser.parse("Doe, John <john@example.com>, Мария <m@example.ru>") == [
            EmailAddress(name: "Doe, John", email: "john@example.com"),
            EmailAddress(name: "Мария", email: "m@example.ru"),
        ])
    }

    @Test func groupsAndComments() {
        #expect(AddressParser.parse("undisclosed-recipients:;").isEmpty)
        #expect(AddressParser.parse("Team: a@x.org, B <b@x.org>;, c@y.org") == [
            EmailAddress(email: "a@x.org"), EmailAddress(name: "B", email: "b@x.org"), EmailAddress(email: "c@y.org"),
        ])
        #expect(AddressParser.parse("john@example.com (John Smith)") ==
            [EmailAddress(name: "John Smith", email: "john@example.com")])
        #expect(AddressParser.parse("<only@example.com>") == [EmailAddress(email: "only@example.com")])
        #expect(AddressParser.parse("").isEmpty)
    }
}

@Suite struct EntityTests {
    @Test func snippetEntities() {
        #expect(HTMLEntities.decode("It&#39;s &quot;a&quot; &amp; b &lt;c&gt; &#x41;&nbsp;z") == "It's \"a\" & b <c> A z")
        #expect(HTMLEntities.decode("&unknown; & &#0;") == "&unknown; & &#0;")
        #expect(HTMLEntities.decode("plain") == "plain")
    }
}
