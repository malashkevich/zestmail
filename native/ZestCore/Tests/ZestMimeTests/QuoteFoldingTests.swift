import Foundation
import Testing
@testable import ZestMime

@Suite("Quote at the end of a reply")
struct QuoteFoldingTests {
    /// The visible text after folding, without markup; nil: nothing was hidden.
    private func reply(_ html: String) -> String? {
        QuoteFolding.split(html: html).map { PlainText.from(html: $0.reply).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    @Test func gmail() {
        #expect(reply(#"<div dir="ltr">Yes &amp; no</div><br><div class="gmail_quote gmail_quote_container"><div dir="ltr" class="gmail_attr">On Mon, 21 Dec 2026, Ann &lt;<a href="mailto:a@b.co">a@b.co</a>&gt; wrote:<br></div><blockquote class="gmail_quote"><div>Old</div><blockquote>Older</blockquote></blockquote></div>"#) == "Yes & no")
    }

    @Test func ownReplies() {
        let quote = MessageQuote.wrap("<p>Old</p>", intro: "On 21 Dec 2026, Ann wrote:", indented: true)
        #expect(reply(MessageQuote.outgoing(body: "<p>New</p>", quote: quote)) == "New")
    }

    @Test func appleMailAndThunderbird() {
        #expect(reply(#"<div>New</div><div><br><blockquote type="cite"><div>On 21 Dec 2026, Ann wrote:</div>Old</blockquote></div><br>"#) == "New")
        #expect(reply(#"<p>New</p><div class="moz-cite-prefix">On 12/21/26 10:00, Ann wrote:<br></div><blockquote type="cite" cite="mid:x">Old</blockquote>"#) == "New")
    }

    @Test func outlook() {
        #expect(reply(#"<div>New</div><div id="appendonsend"></div><hr><div id="divRplyFwdMsg"><b>From:</b> Ann</div><div>Old</div>"#) == "New")
        #expect(reply(#"<p>New</p><div><div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in"><p><b>From:</b> Ann<br><b>Sent:</b> Monday</p></div></div><p>Old</p>"#) == "New")
    }

    @Test func attributionAboveABareQuote() {
        #expect(reply(#"<div>Новое</div><div>21.12.2026, 10:00, "Анна" &lt;a@b.co&gt;:</div><blockquote>Старое</blockquote>"#) == "Новое")
    }

    /// The author's words are never hidden.
    @Test func answersBetweenAndBelowQuotes() {
        #expect(reply("<blockquote>Question?</blockquote><p>Answer</p>") == nil)
        #expect(reply(#"<p>See below</p><div class="gmail_quote"><div>On 21 Dec 2026, Ann wrote:</div><blockquote>One?</blockquote><p>Yes</p></div>"#) == nil)
        let mixed = reply(#"<p>Below</p><div class="gmail_quote"><div>On 21 Dec 2026, Ann wrote:</div><blockquote>One?</blockquote><p>Yes</p><blockquote>Two?</blockquote></div>"#)
        #expect(mixed?.contains("Yes") == true && mixed?.contains("One?") == true && mixed?.contains("Two?") == false)
        #expect(reply(#"<p>New</p><blockquote>Old</blockquote><img src="cid:chart">"#) == nil)
    }

    @Test func forwardsStay() {
        #expect(reply(#"<p>FYI</p><div class="gmail_quote"><div class="gmail_attr">---------- Forwarded message ---------<br>From: Ann</div><p>Text</p></div>"#) == nil)
        #expect(reply(#"<p>FYI</p><blockquote type="cite"><div>Begin forwarded message:</div>Text</blockquote>"#) == nil)
        #expect(QuoteFolding.split(ParsedMessage(subject: "Fwd: Hi", html: "<p>FYI</p><blockquote>Text</blockquote>")) == nil)
    }

    /// Outlook's "Forward" used to answer: the thread already has what is below the line.
    @Test func forwardInsideAThread() {
        let html = #"<div>Perfect, thank you!</div><div>Sarah</div><hr style="display:inline-block;width:98%"><div id="divRplyFwdMsg"><b>From:</b> Alex<br><b>Sent:</b> Tuesday</div><div>Hi Sarah</div>"#
        let message = ParsedMessage(subject: "Fw: Scope", html: html)
        #expect(MessageRenderer.renderParts(message).quote == nil)
        let parts = MessageRenderer.renderParts(message, followsEarlier: true)
        #expect(parts.message.html.contains("Perfect") && !parts.message.html.contains("<hr") && !parts.message.html.contains("Hi Sarah"))
        #expect(parts.quote?.html.contains("Hi Sarah") == true)
        // The same without Outlook's ids.
        #expect(reply("<p>Perfect</p><hr><p><b>From:</b> Alex</p><p>Hi Sarah</p>") == "Perfect")
        #expect(reply("<p>One</p><hr><p>Two</p>") == nil)
    }

    @Test func nothingToHide() {
        #expect(reply("<p>Hello</p>") == nil)
        // Only a quote: there would be nothing to read.
        #expect(reply("<blockquote>Old</blockquote>") == nil)
        #expect(reply(#"<style>p { color: red }</style><blockquote>Old</blockquote>"#) == nil)
        #expect(reply(#"<div style="border-top: 1px solid #ccc">Total: 5</div>"#) == nil)
    }

    @Test func plainText() {
        #expect(QuoteFolding.split(text: "New\n\nOn 21 Dec 2026, Ann <a@b.co> wrote:\n> Old\n>\n> Older\n")?.reply == "New")
        #expect(QuoteFolding.split(text: "New\r\n\r\nOn Mon, 21 Dec 2026 at 10:00, Ann\r\n<a@b.co> wrote:\r\n\r\n> Old")?.reply == "New")
        #expect(QuoteFolding.split(text: "New\n-----Original Message-----\nFrom: Ann\nOld")?.reply == "New")
        #expect(QuoteFolding.split(text: "> One?\nYes")?.reply == nil)
        #expect(QuoteFolding.split(text: "> Old")?.reply == nil)
        #expect(QuoteFolding.split(text: "Hello")?.reply == nil)
    }

    @Test func noEmptyLinesAboveTheQuote() {
        #expect(QuoteFolding.split(html: "<p>New</p>\n<br> <br><blockquote>Old</blockquote>")?.reply == "<p>New</p>")
    }

    @Test func rendering() {
        let html = #"<style>p { color: #123456 }</style><p title="a &quot;b&quot;">New</p><blockquote><img src="https://x.example/a.png">Old</blockquote>"#
        let message = ParsedMessage(subject: "Re: Hi", html: html)
        let parts = MessageRenderer.renderParts(message)
        #expect(!parts.message.blockedRemoteImages && parts.quote?.blockedRemoteImages == true)
        #expect(parts.message.html.contains("#123456") && parts.message.html.contains("New") && !parts.message.html.contains("Old"))
        #expect(parts.quote?.html.contains("#123456") == true && parts.quote?.html.contains("Old") == true && parts.quote?.html.contains("New") == false)
        #expect(MessageRenderer.renderParts(ParsedMessage(html: "<p>Hello</p>")).quote == nil)
        let whole = MessageRenderer.render(message)
        #expect(whole.blockedRemoteImages && whole.html.contains("Old"))
    }
}
