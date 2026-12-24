import Foundation
import Testing
@testable import ZestMime

@Suite struct PrintedHeaderTests {
    private let header = PrintedHeader(title: "Plans <b>&</b> prices", lines: [.init("From", "Ann <ann@example.com>"), .init("Date", "Monday")])

    @Test func isAboveTheMessageAndEscaped() throws {
        for raw in ["Content-Type: text/html\r\n\r\n<p>Hello</p>", "Content-Type: text/plain\r\n\r\nHello"] {
            let message = try MimeParser.parse(Data(raw.utf8))
            let page = MessageRenderer.render(message, options: RenderOptions(header: header)).html
            let title = try #require(page.range(of: "Plans &lt;b&gt;&amp;&lt;/b&gt; prices")), text = try #require(page.range(of: "Hello"))
            #expect(title.lowerBound < text.lowerBound)
            #expect(page.contains("Ann &lt;ann@example.com&gt;"))
            // Nothing else changes, so what is printed is what the reader shows.
            #expect(!MessageRenderer.render(message).html.contains("Plans"))
        }
    }
}
