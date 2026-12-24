import Foundation
import Testing
@testable import ZestMime

/// A sample from Fixtures (copied into the test bundle as a folder).
func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "eml", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

func parseFixture(_ name: String) throws -> ParsedMessage {
    try MimeParser.parse(fixture(name))
}

@Suite("MimeParser")
struct ParserTests {
    @Test func alternativeWithEncodedHeaders() throws {
        let m = try parseFixture("alternative")
        #expect(m.subject == "Привет, мир — тест")
        #expect(m.from == [ParsedAddress(name: "Анна Смирнова", email: "anna@example.org")])
        #expect(m.to == [ParsedAddress(name: "Bob Example", email: "bob@example.com"),
                         ParsedAddress(name: nil, email: "carol@example.com")])
        #expect(m.cc == [ParsedAddress(name: "Дмитрий", email: "dima@example.net")])
        #expect(m.messageID == "alt-1@example.org")
        #expect(m.inReplyTo == "parent@example.org")
        #expect(m.references == ["root@example.org", "parent@example.org"])
        let date = try #require(m.date)
        #expect(date == ISO8601DateFormatter().date(from: "2026-12-21T07:15:00Z"))

        let text = try #require(m.text)
        #expect(text.contains("Привет, мир!"))
        #expect(text.contains("100 € — подробности"))
        let html = try #require(m.html)
        #expect(html.contains("<b>мир</b>"))
        #expect(m.attachments.isEmpty)
    }

    /// Parts of a message with a calendar among the alternatives, and of one with a file.
    private func message(_ type: String, _ parts: [String]) throws -> ParsedMessage {
        let text = "From: ann@example.com\nSubject: x\nMIME-Version: 1.0\nContent-Type: \(type); boundary=B\n\n"
            + parts.map { "--B\n\($0)\n" }.joined() + "--B--\n"
        return try MimeParser.parse(Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8))
    }

    @Test func theCalendarPartIsFoundWhereverItIs() throws {
        let plain = "Content-Type: text/plain\n\nJoin us"
        let ics = "BEGIN:VCALENDAR\nMETHOD:REQUEST\nSUMMARY:Встреча\nEND:VCALENDAR"
        let part = "Content-Type: text/calendar; charset=utf-8; method=REQUEST\nContent-Transfer-Encoding: base64\n\n" + Data(ics.utf8).base64EncodedString()
        let file = "Content-Type: application/ics; name=invite.ics\nContent-Disposition: attachment; filename=invite.ics\nContent-Transfer-Encoding: base64\n\n"
            + Data("BEGIN:VCALENDAR\nEND:VCALENDAR".utf8).base64EncodedString()

        // Among the alternatives it is not an attachment.
        var m = try message("multipart/alternative", [plain, part])
        #expect(m.calendar == ics && m.attachments.isEmpty && m.text?.contains("Join us") == true)
        // The part of the body wins over the file.
        m = try message("multipart/mixed", [file, part])
        #expect(m.calendar == ics && m.attachments.count == 2)
        m = try message("multipart/mixed", [plain, file])
        #expect(m.calendar == "BEGIN:VCALENDAR\nEND:VCALENDAR" && m.attachments.map(\.filename) == ["invite.ics"])
        m = try message("multipart/mixed", ["Content-Type: multipart/alternative; boundary=C\n\n--C\n\(plain)\n--C\n\(part)\n--C--", file])
        #expect(m.calendar == ics && m.attachments.map(\.filename) == ["invite.ics"])
        // Neither other files nor an empty part count.
        m = try message("multipart/mixed", [plain, "Content-Type: application/octet-stream; name=a.ics\n\nnothing", "Content-Type: text/plain; name=a.txt\n\n" + ics])
        #expect(m.calendar == nil)
        #expect(try MimeParser.parse(Data("Content-Type: text/calendar\r\n\r\nBEGIN:VCALENDAR\r\nEND:VCALENDAR".utf8)).calendar?.hasPrefix("BEGIN:VCALENDAR") == true)
    }

    @Test func mixedWithAttachments() throws {
        let m = try parseFixture("mixed-attachments")
        #expect(m.text?.contains("Please find the invoice attached.") == true)
        #expect(m.html == nil)
        #expect(m.attachments.count == 2)
        let pdf = try #require(m.attachments.first { $0.filename == "invoice.pdf" })
        #expect(pdf.mimeType == "application/pdf")
        #expect(pdf.isInline == false)
        #expect(String(decoding: pdf.data, as: UTF8.self).hasPrefix("%PDF-1.4"))
        #expect(pdf.id == "2")
        // A text part with attachment is an attachment, not a continuation of the message text.
        let notes = try #require(m.attachments.first { $0.filename == "notes.txt" })
        #expect(String(decoding: notes.data, as: UTF8.self) == "заметки")
        #expect(m.text?.contains("заметки") == false)
    }

    @Test func relatedInlineImage() throws {
        let m = try parseFixture("related-cid")
        #expect(m.html?.contains("cid:logo@zestmail") == true)
        #expect(m.text?.contains("Logo: [logo] Bye") == true)
        let logo = try #require(m.attachments.first { $0.contentID == "logo@zestmail" })
        #expect(logo.isInline)
        #expect(logo.mimeType == "image/png")
        #expect(logo.filename == "logo.png")
        #expect(logo.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(logo.id == "1.2")
        // An image with a Content-ID that the HTML does not refer to is an ordinary attachment.
        let photo = try #require(m.attachments.first { $0.filename == "photo.png" })
        #expect(photo.contentID == "unused@zestmail")
        #expect(photo.isInline == false)
        #expect(m.attachments.count == 2)
    }

    @Test func koi8rHeadersAndBody() throws {
        let m = try parseFixture("koi8r")
        #expect(m.subject == "Отчёт за квартал")
        #expect(m.from.first?.name == "Иван Петров")
        #expect(m.from.first?.email == "ivan@example.ru")
        let text = try #require(m.text)
        #expect(text.contains("Добрый день!"))
        #expect(text.contains("Это письмо в кодировке KOI8-R."))
    }

    @Test func windows1251HtmlOnly() throws {
        let m = try parseFixture("windows1251")
        #expect(m.subject == "Счёт на оплату")
        #expect(m.from.first?.name == "Бухгалтерия")
        #expect(m.text == nil)
        let html = try #require(m.html)
        #expect(html.contains("Счёт №42"))
        #expect(m.previewText() == "Счёт №42 Сумма: 1 500 ₽")
    }

    @Test func attachedMessageIsOneEmlAttachment() throws {
        let m = try parseFixture("attached-message")
        #expect(m.text?.contains("See the forwarded message.") == true)
        #expect(m.text?.contains("Inner body text") == false)
        #expect(m.attachments.count == 2)
        let first = m.attachments[0]
        #expect(first.mimeType == "message/rfc822")
        #expect(first.filename == "Исходное письмо.eml")
        let inner = try MimeParser.parse(first.data)
        #expect(inner.subject == "Исходное письмо")
        #expect(inner.text?.contains("Inner body text.") == true)
        #expect(inner.messageID == "inner-1@example.com")
        let second = m.attachments[1]
        #expect(second.filename == "saved.eml")
        #expect(try MimeParser.parse(second.data).subject == "second")
    }

    @Test func rfc2231AndEncodedFilenames() throws {
        let m = try parseFixture("rfc2231-filenames")
        let names = m.attachments.map(\.filename)
        #expect(names == ["Отчёт 2026.pdf", "Договор поставки №7.docx", "картинка.png"])
        #expect(m.attachments.map(\.id) == ["2", "3", "4"])
    }

    @Test func oddHeadersDoNotCrash() throws {
        let m = try parseFixture("odd-headers")
        #expect(m.subject == "plain subject folded onto two lines")
        #expect(m.from.isEmpty)
        #expect(m.to.map(\.email) == ["alice@example.com", "bob@example.com"])
        #expect(m.date == nil)
        #expect(m.references == ["a@example.com", "b@example.com"])
        #expect(m.text?.contains("Body without any MIME headers.") == true)
        #expect(m.attachments.isEmpty)
    }

    @Test func flowedTextIsJoined() throws {
        let m = try parseFixture("flowed")
        let text = try #require(m.text)
        #expect(text.contains("because it is flowed text and should be joined."))
        #expect(text.contains("> quoted line"))
    }

    @Test func emptyDataThrows() {
        #expect(throws: MimeError.self) { try MimeParser.parse(Data()) }
    }

    @Test(arguments: [
        "Subject: only headers\r\n",
        "no headers at all, just text",
        "Content-Type: multipart/mixed; boundary=\"X\"\r\n\r\n--X\r\nContent-Type: text/plain\r\n\r\nunterminated",
        "Content-Type: multipart/alternative\r\n\r\nno boundary parameter",
        "Content-Type: text/html; charset=no-such-charset\r\n\r\n<p>caf\u{e9}</p>",
        "Content-Type: application/octet-stream\r\nContent-Transfer-Encoding: base64\r\n\r\n!!!not base64!!!",
        "From: =?utf-8?B?broken\r\nSubject: =?unknown-charset?Q?abc?=\r\n\r\nbody",
        "Subject: lf only\nFrom: a@b.c\n\nbody with LF line endings\n",
    ])
    func malformedInputDoesNotCrash(_ raw: String) throws {
        // The main thing is not to crash; parsing a malformed message may also throw MimeError.
        _ = try? MimeParser.parse(Data(raw.utf8))
    }

    @Test func lfOnlyMessage() throws {
        let m = try MimeParser.parse(Data("Subject: lf only\nFrom: Ann <a@b.c>\n\nbody with LF\n".utf8))
        #expect(m.subject == "lf only")
        #expect(m.from.first?.email == "a@b.c")
        #expect(m.text?.contains("body with LF") == true)
    }

    @Test func undeclared8bitHeaderFallsBack() throws {
        // A UTF-8 subject without RFC 2047 encoding: many programs write it this way.
        var raw = Data("Subject: ".utf8)
        raw.append(Data("Тема без кодирования".utf8))
        raw.append(Data("\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nтекст\r\n".utf8))
        let m = try MimeParser.parse(raw)
        #expect(m.subject == "Тема без кодирования")
        #expect(m.text?.contains("текст") == true)
    }
}
