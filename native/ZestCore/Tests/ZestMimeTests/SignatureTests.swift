import Testing
@testable import ZestMime

struct SignatureTests {
    @Test func plainTextBecomesParagraphs() {
        #expect(MessageSignature.html(" Ann <CEO>\r\n\nR&D ") == "<p>Ann &lt;CEO&gt;</p><p></p><p>R&amp;D</p>")
        #expect(MessageSignature.html(" \n\t") == nil)
    }

    @Test func signatureIsFoundInTheMessage() throws {
        let signature = "<table><tr><td><div>Ann<div>CEO</div></div></td></tr></table>"
        let html = "<p>Hi</p>" + MessageSignature.body(signature) + "<p>PS</p>"
        let parts = try #require(MessageSignature.split(html))
        #expect(parts.before == "<p>Hi</p><p></p><p></p>" && parts.signature == signature && parts.after == "<p>PS</p>")
        #expect(MessageSignature.removed(from: html) == "<p>Hi</p><p></p><p></p><p>PS</p>")
        #expect(MessageSignature.split("<p>Hi</p>") == nil && MessageSignature.removed(from: "<p>Hi</p>") == "<p>Hi</p>")
    }

    @Test func untouchedMessageIsRecognized() {
        let signature = "<p>Ann</p><p><img src=\"https://example.com/logo.png\"></p>"
        #expect(MessageSignature.isAlone(signature, in: MessageSignature.body(signature)))
        #expect(!MessageSignature.isAlone(signature, in: "<p>Hello</p>" + MessageSignature.body(signature)))
        #expect(!MessageSignature.isAlone(signature, in: "<p><img src=\"data:image/png;base64,AA\"></p>" + MessageSignature.body(signature)))
        #expect(MessageSignature.isAlone(plain: "Ann\nCEO", in: "<p></p><p>Ann</p><p>CEO</p>"))
    }

    @Test func signatureOfEarlierVersionsIsMarked() {
        let plain = "Ann & Co\n\nCEO"
        #expect(MessageSignature.marked(plain: plain, in: "<p>Hi</p><p></p><p>Ann &amp; Co</p><p></p><p><a href=\"#\">CEO</a></p><p>PS</p>")
                == "<p>Hi</p><p></p><div class=\"zest-signature\"><p>Ann &amp; Co</p><p></p><p><a href=\"#\">CEO</a></p></div><p>PS</p>")
        // Changed, in a list, and marked already.
        #expect(MessageSignature.marked(plain: plain, in: "<p>Ann &amp; Co</p><p>x</p><p>CEO</p>") == nil)
        #expect(MessageSignature.marked(plain: "Ann", in: "<ul><li><p>Ann</p></li></ul>") == nil)
        #expect(MessageSignature.marked(plain: "Ann", in: MessageSignature.body("<p>Ann</p>")) == nil)
        #expect(MessageSignature.marked(plain: "Ann", in: "<p>Ann</p><p>and</p><p>Ann</p>") == "<p>Ann</p><p>and</p><div class=\"zest-signature\"><p>Ann</p></div>")
    }

    @Test func importedSignatureIsSafeAndKeepsItsLook() throws {
        let safe = try #require(MessageSignature.sanitized("""
            <div onclick="x()"><b style="color:#336600">Ann</b><script>alert(1)</script><a href="javascript:x()">bad</a>\
            <a href="https://example.com">site</a><img src="https://example.com/logo.png" width="80" onerror="x()"></div>
            """))
        #expect(!safe.contains("script") && !safe.contains("onclick") && !safe.contains("onerror"))
        #expect(safe.contains("https://example.com/logo.png") && safe.contains("href=\"https://example.com\"") && safe.contains("color"))
        #expect(MessageSignature.sanitized("<div><br></div>") == nil && MessageSignature.sanitized("<script>x</script>") == nil)
    }

    /// The draft goes to the server and comes back through the sanitizer.
    @Test func signatureSurvivesTheServer() throws {
        let sent = MessageQuote.outgoing(body: "<p>Hi</p>" + MessageSignature.body("<p>Ann</p>"), quote: nil)
        let back = MessageRenderer.quotableHTML(ParsedMessage(html: sent))
        #expect(PlainText.from(html: try #require(MessageSignature.split(back)).signature).contains("Ann"))
    }
}

struct AttachmentMentionTests {
    @Test(arguments: [
        "I attach the report", "See attached.", "The attachments are below", "(attachment)", "ENCLOSED please find it", "Attaching it now",
        "Отчёт во вложении", "Смотри вложение!", "Прикрепляю договор", "прикрепил файл", "Прикреплённый файл", "Файл прикреплён.",
        "Прилагаю счёт", "см. вложения", "Документы приложены",
    ])
    func isFound(_ text: String) { #expect(AttachmentMention.isPresent(in: "<p>\(text)</p>")) }

    @Test(arguments: [
        "Hello there", "unattached", "detachment", "The attache called", "reattachable", "https://example.com/attachment/1", "attachments@example.com",
        "Приложение не работает", "в приложении есть кнопка", "вложенность папок", "крепление", "Положение дел", "",
    ])
    func isNotFound(_ text: String) { #expect(!AttachmentMention.isPresent(in: "<p>\(text)</p>")) }

    @Test func quotesAndTheSignatureDoNotCount() {
        #expect(!AttachmentMention.isPresent(in: "<p>Thanks</p><blockquote><p>See <b>attached</b></p><blockquote>attached</blockquote></blockquote>"))
        #expect(!AttachmentMention.isPresent(in: "<p>Hi</p>" + MessageSignature.body("<p>Attachments are scanned</p>")))
        #expect(AttachmentMention.isPresent(in: "<blockquote>x</blockquote><p>it is atta<b>ched</b></p>" + MessageSignature.body("<p>Ann</p>")))
    }
}
