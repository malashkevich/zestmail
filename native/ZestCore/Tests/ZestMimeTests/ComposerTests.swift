import Foundation
import Testing
@testable import ZestMime

private let me = ParsedAddress(name: "Алексей М", email: "me@example.com")

private func message(_ change: (inout OutgoingMessage) -> Void = { _ in }) -> OutgoingMessage {
    var message = OutgoingMessage(from: me, messageID: "id-1@example.com")
    message.to = [ParsedAddress(name: "Ann", email: "ann@example.com")]
    message.html = "<p>Hello</p>"
    change(&message)
    return message
}

private func roundTrip(_ message: OutgoingMessage) throws -> (raw: String, parsed: ParsedMessage) {
    let data = MessageComposer.compose(message)
    return (String(decoding: data, as: UTF8.self), try MimeParser.parse(data))
}

@Suite struct ComposerTests {
    @Test func headersSurviveRoundTrip() throws {
        let subject = "Договор на поставку: очень длинная тема, которая точно не поместится в одну строку 👨‍👩‍👧 и ещё немного"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let (raw, parsed) = try roundTrip(message {
            $0.to = [ParsedAddress(name: "O'Neil, \"Bob\"", email: "bob@example.com"), ParsedAddress(email: "x@example.com")]
            $0.cc = [ParsedAddress(name: "Очень Длинное Имя Получателя С Отчеством И Должностью", email: "cc@example.com")]
            $0.bcc = [ParsedAddress(email: "secret@example.com")]
            $0.subject = subject
            $0.date = date
            $0.inReplyTo = "parent@x"
            $0.references = (0..<20).map { "reference-number-\($0)@example.com" }
        })
        #expect(parsed.from == [me])
        #expect(parsed.to == [ParsedAddress(name: "O'Neil, \"Bob\"", email: "bob@example.com"), ParsedAddress(email: "x@example.com")])
        #expect(parsed.cc.first?.name == "Очень Длинное Имя Получателя С Отчеством И Должностью")
        #expect(parsed.bcc.map(\.email) == ["secret@example.com"])
        #expect(parsed.subject == subject)
        #expect(parsed.date == date)
        #expect(parsed.messageID == "id-1@example.com")
        #expect(parsed.inReplyTo == "parent@x")
        #expect(parsed.references.count == 20)
        #expect(raw.utf8.allSatisfy { $0 < 0x80 })
        #expect(raw.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 200 && !$0.contains("\n") })
    }

    @Test(arguments: ["Plain subject", "", "a  b", "=?not?=", String(repeating: "long words here ", count: 30) + "end",
                      String(repeating: "x", count: 1200)])
    func subjects(_ subject: String) throws {
        let (raw, parsed) = try roundTrip(message { $0.subject = subject })
        #expect(parsed.subject == (subject == "a  b" ? "a b" : subject))
        #expect(raw.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 998 })
    }

    @Test func headerInjectionIsImpossible() throws {
        let (raw, parsed) = try roundTrip(message {
            $0.subject = "Hi\r\nBcc: evil@example.com"
            $0.to = [ParsedAddress(name: "A\r\nX-Evil: 1", email: "a@example.com>\r\nX-Evil: 2")]
            $0.inReplyTo = "x>\r\nX-Evil: 3"
            $0.attachments = [.init(filename: "a\r\nX-Evil: 4\".txt", mimeType: "text/plain\r\nX-Evil: 5", data: Data("x".utf8))]
        })
        #expect(parsed.bcc.isEmpty)
        #expect(!raw.components(separatedBy: "\r\n").contains { $0.hasPrefix("X-Evil") || $0.hasPrefix("Bcc") })
    }

    @Test func bodyHasTextAndHTML() throws {
        let (_, parsed) = try roundTrip(message { $0.html = "<p>Привет</p><p><b>мир</b> &amp; all</p>" })
        #expect(parsed.html?.contains("<b>мир</b>") == true)
        #expect(parsed.text?.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines) == "Привет\nмир & all")
        #expect(parsed.attachments.isEmpty)
    }

    @Test func attachmentsAreByteExact() throws {
        let bytes = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let eml = Data("Subject: inner\n\nbody\n".utf8)
        let (_, parsed) = try roundTrip(message {
            $0.attachments = [.init(filename: "Счёт №5 (копия).pdf", mimeType: "application/pdf", data: bytes),
                              .init(filename: "mail.eml", mimeType: "message/rfc822", data: eml),
                              .init(filename: "empty.bin", mimeType: "nonsense", data: Data())]
        })
        #expect(parsed.attachments.map(\.filename) == ["Счёт №5 (копия).pdf", "mail.eml", "empty.bin"])
        #expect(parsed.attachments.map(\.mimeType) == ["application/pdf", "application/octet-stream", "application/octet-stream"])
        #expect(parsed.attachments.map(\.data) == [bytes, eml, Data()])
        #expect(parsed.attachments.allSatisfy { !$0.isInline })
    }

    @Test func dataImagesBecomeInlineParts() throws {
        let image = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let url = "data:image/png;base64,\(image.base64EncodedString())"
        let (raw, parsed) = try roundTrip(message {
            $0.html = "<p>a<img src=\"\(url)\"><img alt='x' src='\(url)'></p><img src=\"https://example.com/a.png\">"
        })
        #expect(!raw.contains("data:image"))
        let part = try #require(parsed.attachments.first)
        #expect(parsed.attachments.count == 1) // the same image is one part
        #expect(part.isInline && part.data == image && part.mimeType == "image/png")
        #expect(parsed.html?.contains("https://example.com/a.png") == true)
        // The draft opens again with the same image.
        #expect(MessageRenderer.quotableHTML(parsed).contains(url))
    }

    @Test func quoteIsFoundAgain() throws {
        let quote = MessageQuote.wrap("<table><tr><td>Old</td></tr></table>", intro: "On <Monday>, Ann wrote:", indented: true)
        let html = MessageQuote.outgoing(body: "<p>New</p><p></p>", quote: quote)
        let (_, parsed) = try roundTrip(message { $0.html = html })
        let (body, found) = MessageQuote.split(MessageRenderer.quotableHTML(parsed))
        #expect(body.contains("New") && !body.contains("Old"))
        #expect(found?.contains("<table>") == true && found?.contains("On &lt;Monday&gt;") == true)
        #expect(MessageQuote.split("<p>x</p>").quote == nil)
    }

    @Test func quotableIsSanitized() {
        let html = "<style>p{color:red}</style><p onclick=\"x()\">A<script>alert(1)</script></p><img src=\"https://t.example/p.gif\">"
        let quoted = MessageRenderer.quotableHTML(ParsedMessage(html: html))
        #expect(!quoted.contains("script") && !quoted.contains("onclick") && !quoted.contains("color:red"))
        #expect(quoted.contains("https://t.example/p.gif"))
        #expect(MessageRenderer.quotableHTML(ParsedMessage(text: "a <b>\nc")) == "<div>a &lt;b&gt;<br>c</div>")
    }

    @Test func replyToIsParsed() throws {
        let parsed = try MimeParser.parse(Data("From: a@x.com\r\nReply-To: List <list@x.com>\r\n\r\nHi".utf8))
        #expect(parsed.replyTo == [ParsedAddress(name: "List", email: "list@x.com")])
    }
}
