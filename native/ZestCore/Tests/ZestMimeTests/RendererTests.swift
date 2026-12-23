import Foundation
import Testing
@testable import ZestMime

@Suite("MessageRenderer")
struct RendererTests {
    @Test func documentHasCspAndBaseStyles() {
        let out = MessageRenderer.render(ParsedMessage(html: "<p>Hello</p>"))
        #expect(out.html.hasPrefix("<!DOCTYPE html>"))
        #expect(out.html.contains(#"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'"#))
        #expect(out.html.contains("script-src 'none'"))
        #expect(out.html.contains("form-action 'none'"))
        #expect(out.html.contains("base-uri 'none'"))
        #expect(out.html.contains("-apple-system"))
        #expect(out.html.contains("<p>Hello</p>"))
        #expect(out.blockedRemoteImages == false)
        // The CSP is the first thing the browser sees after the charset.
        let csp = out.html.range(of: "Content-Security-Policy")!.lowerBound
        let firstStyle = out.html.range(of: "<style>")!.lowerBound
        #expect(csp < firstStyle)
    }

    @Test func remoteImagesAllowedWidenCsp() {
        let out = MessageRenderer.render(ParsedMessage(html: #"<img src="https://cdn.example/a.png">"#),
                                         options: RenderOptions(allowRemoteImages: true))
        #expect(out.html.contains("img-src data: https: http:"))
        #expect(out.html.contains("https://cdn.example/a.png"))
        #expect(out.blockedRemoteImages == false)
    }

    @Test func cidImagesBecomeDataUrls() throws {
        let m = try parseFixture("related-cid")
        let out = MessageRenderer.render(m)
        #expect(!out.html.contains("cid:"))
        #expect(out.html.contains(#"<img src="data:image/png;base64,iVBORw0KGgo"#))
        #expect(out.blockedRemoteImages == false)
    }

    @Test func hostileFixtureIsDefanged() throws {
        let m = try parseFixture("hostile-html")
        let out = MessageRenderer.render(m)
        let lower = out.html.lowercased()
        for bad in ["<script", "onload", "onclick", "javascript:", "evil.example", "tracker.example", "<iframe",
                    "<form", "<input", "http-equiv=\"refresh\"", "<base", "<link", "@import"] {
            #expect(!lower.contains(bad), "\(bad) leaked")
        }
        #expect(out.blockedRemoteImages)
        #expect(out.html.contains(#"<a href="https://example.org/ok" rel="noopener noreferrer">ok</a>"#))
        #expect(out.html.contains("data:image/png;base64,"))
        #expect(out.html.contains(#"<body class="zestmail-html" style="background-color: #fafafa">"#))
        #expect(out.html.contains(".x{background:none}"))
    }

    @Test func hostileFixtureWithImagesAllowed() throws {
        let out = MessageRenderer.render(try parseFixture("hostile-html"), options: RenderOptions(allowRemoteImages: true))
        #expect(out.html.contains("https://tracker.example/pixel.gif"))
        #expect(!out.html.contains("evil.example"))
        #expect(!out.html.lowercased().contains("@import"))
        #expect(out.blockedRemoteImages == false)
    }

    @Test func textMessageIsEscapedAndLinked() {
        let text = "Hi <b>Bob</b> & co,\nsee https://example.org/a_(b)?x=1&y=2. Or www.example.com,\nwrite to anna.s@example.org!\n> quoted https://q.example\njavascript:alert(1)"
        let out = MessageRenderer.render(ParsedMessage(text: text))
        #expect(out.html.contains("Hi &lt;b&gt;Bob&lt;/b&gt; &amp; co,"))
        #expect(out.html.contains(#"<a href="https://example.org/a_(b)?x=1&amp;y=2" rel="noopener noreferrer">https://example.org/a_(b)?x=1&amp;y=2</a>."#))
        #expect(out.html.contains(#"<a href="https://www.example.com" rel="noopener noreferrer">www.example.com</a>,"#))
        #expect(out.html.contains(#"<a href="mailto:anna.s@example.org" rel="noopener noreferrer">anna.s@example.org</a>!"#))
        #expect(out.html.contains(#"<span class="zestmail-quote">&gt; quoted <a href="https://q.example""#))
        #expect(!out.html.contains(#"href="javascript"#))
        #expect(out.html.contains(#"class="zestmail-text""#))
    }

    @Test func linkInParenthesesDropsClosingParen() {
        let out = TextToHtml.linkify("(see https://example.org/x)")
        #expect(out == #"(see <a href="https://example.org/x" rel="noopener noreferrer">https://example.org/x</a>)"#)
    }

    @Test func textFixtureRenders() throws {
        let out = MessageRenderer.render(try parseFixture("koi8r"))
        #expect(out.html.contains("Добрый день!"))
        #expect(out.html.contains("white-space: pre-wrap"))
    }

    @Test func emptyMessageRendersEmptyBody() {
        let out = MessageRenderer.render(ParsedMessage())
        #expect(out.html.contains(#"<div class="zestmail-message zestmail-plain"></div>"#))
        #expect(out.blockedRemoteImages == false)
    }

    @Test func darkModeForText() {
        let out = MessageRenderer.render(ParsedMessage(text: "hi"), options: RenderOptions(darkMode: true))
        #expect(out.html.contains(#"<meta name="color-scheme" content="dark">"#))
        #expect(out.html.contains("background: #1f231f"))
    }

    @Test func darkModeForHtmlWithoutSupportUsesPaper() {
        let out = MessageRenderer.render(ParsedMessage(html: "<p style=\"color:#333\">hi</p>"), options: RenderOptions(darkMode: true))
        #expect(out.html.contains(#"<meta name="color-scheme" content="light">"#))
        #expect(out.html.contains("body { background: #ffffff"))
        #expect(out.isOnPaper)
    }

    @Test func darkModeForHtmlWithoutColorsIsDark() {
        let dark = RenderOptions(darkMode: true)
        let plain = MessageRenderer.render(ParsedMessage(html: "<div dir=\"ltr\">hi <b>there</b></div>"), options: dark)
        #expect(plain.html.contains("background: #1f231f; color: #e6e6e6") && !plain.isOnPaper)
        for html in [##"<table bgcolor="#eeeeee"><tr><td>a</td></tr></table>"##, "<style>p { color: #222 }</style><p>a</p>",
                     #"<p>a</p><img src="https://example.com/logo.png">"#] {
            #expect(MessageRenderer.render(ParsedMessage(html: html), options: dark).isOnPaper)
        }
    }

    @Test func darkModeForHtmlThatSupportsIt() {
        let html = #"<meta name="color-scheme" content="light dark"><p>hi</p>"#
        let out = MessageRenderer.render(ParsedMessage(html: html), options: RenderOptions(darkMode: true))
        #expect(out.html.contains(#"<meta name="color-scheme" content="light dark">"#))
        #expect(out.html.contains("prefers-color-scheme: dark"))
    }

    @Test func lightModeIsLight() {
        let out = MessageRenderer.render(ParsedMessage(html: "<p>hi</p>"))
        #expect(out.html.contains(#"<meta name="color-scheme" content="light">"#))
    }
}
