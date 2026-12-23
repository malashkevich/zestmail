import Testing
@testable import ZestMime

@Suite struct PlainTextTests {
    // MARK: - HTML

    @Test(arguments: [
        ("Lunch  at\n noon", "Lunch at noon"),
        ("<p>First</p><p>Second</p>", "First\nSecond"),
        ("<p>First</p><p><br></p><p>Second</p>", "First\n\nSecond"),
        ("a<br><br><br><br>b", "a\n\nb"),
        ("<div><div><div>Deep</div></div></div>out", "Deep\nout"),
        ("<ul><li><p>Milk</p></li><li></li><li>Bread</li></ul>Thanks", "- Milk\n- Bread\nThanks"),
        ("<table><tr><td>Seat</td><td>14C</td></tr><tr><td>Gate</td><td>B7</td></tr></table>", "Seat 14C\nGate B7"),
        ("<pre>if x {\n    y\n}</pre>", "if x {\n    y\n}"),
        ("Fish&nbsp;&amp;&nbsp;chips", "Fish & chips"),
        ("pre<b>fix</b>ed", "prefixed"),
        ("", ""),
    ])
    func layout(_ html: String, _ expected: String) { #expect(PlainText.from(html: html) == expected) }

    @Test func whatNobodyReadsIsLeftOut() {
        #expect(PlainText.from(html: "<html><head><title>T</title><style>p{top:0}</style></head><body>Hello<script>x()</script></body>") == "Hello")
        #expect(PlainText.from(html: "<head><meta charset=utf-8><body>The head is never closed") == "The head is never closed")
    }

    // MARK: - One line

    @Test(arguments: [
        ("Dear all,\r\n\r\n\tthe lift is  fixed.", "Dear all, the lift is fixed."),
        ("Track the parcel <https://t.shop.example/p?id=9&u=3> or call us", "Track the parcel or call us"),
        ("Unsubscribe<HTTP://t.shop.example/very/long/and/cut", "Unsubscribe"),
        ("Write to <help@shop.example>, 2 < 3", "Write to <help@shop.example>, 2 < 3"),
        ("See https://shop.example/faq", "See https://shop.example/faq"),
        ("Agreed.\n> Shall we?\n>> Maybe\nSee you", "Agreed. See you"),
        ("R&amp;D is written like this in HTML", "R&amp;D is written like this in HTML"),
        ("", ""),
    ])
    func line(_ text: String, _ expected: String) { #expect(PlainText.line(of: text) == expected) }

    @Test func lineIsLimited() {
        #expect(PlainText.line(of: "one two three", limit: 7) == "one two")
        #expect(PlainText.line(of: String(repeating: "я", count: 900)).count == 140)
        #expect(PlainText.line(of: "exact", limit: 5) == "exact")
    }

    // MARK: - Message

    @Test func preview() {
        #expect(ParsedMessage(html: "<p>In HTML</p>", text: "In text").previewText() == "In text")
        #expect(ParsedMessage(html: "<p>In</p><p>HTML</p>", text: " \n").previewText() == "In HTML")
        #expect(ParsedMessage(html: "<p>x</p>", text: "> only a quote").previewText() == "")
        #expect(ParsedMessage().previewText() == "")
    }
}
