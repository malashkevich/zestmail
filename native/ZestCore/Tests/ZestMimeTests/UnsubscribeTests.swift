import Foundation
import Testing
@testable import ZestMime

private func headers(_ lines: String) -> MessageHeaders {
    MessageHeaders(raw: Data((lines.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\nList-Unsubscribe: <https://body.example/>").utf8))
}

@Suite("List-Unsubscribe") struct ListUnsubscribeTests {
    @Test(arguments: [
        ("<mailto:leave@list.example?subject=leave>", ["mailto:leave@list.example?subject=leave"]),
        ("<https://list.example/u?a=1,2&b=3>, <mailto:u@list.example>", ["https://list.example/u?a=1,2&b=3", "mailto:u@list.example"]),
        ("(Use this link) <http://list.example/> , (or (nested)) <mailto:u@list.example>", ["http://list.example/", "mailto:u@list.example"]),
        // Whitespace that folding left inside the brackets.
        ("<https://list.example/\tabc def>", ["https://list.example/abcdef"]),
        ("<https://list.example/a> trailing words, <mailto:u@list.example>", ["https://list.example/a", "mailto:u@list.example"]),
        // From the first item without brackets on, the rest is ignored.
        ("<https://list.example/a>, https://list.example/b, <mailto:u@list.example>", ["https://list.example/a"]),
        ("https://list.example/a", []), ("", []), ("<", []), ("<>", []), ("<<https://a.example>", []), (",", []), ("<not a link>", []),
    ])
    func links(_ value: String, _ expected: [String]) {
        #expect(ListUnsubscribe.links(value).map(\.absoluteString) == expected)
    }

    @Test func foldedFieldInAnyCase() throws {
        let found = try #require(ListUnsubscribe(headers("""
            LIST-UNSUBSCRIBE: <mailto:leave@list.example>,
             <https://list.example/unsubscribe/
            \t0123456789>
            List-ID: "Weekly, the letter" <Weekly.List.Example>
            """)))
        #expect(found.web?.absoluteString == "https://list.example/unsubscribe/0123456789")
        #expect(found.mail?.absoluteString == "mailto:leave@list.example")
        #expect(found.listID == "weekly.list.example")
        #expect(found.oneClick == .unavailable)
    }

    @Test func nothingUsable() {
        #expect(ListUnsubscribe(headers("Subject: Hi")) == nil)
        #expect(ListUnsubscribe(headers("List-Unsubscribe: <ftp://list.example/>, <javascript:alert(1)>, <mailto:?subject=x>")) == nil)
        #expect(ListUnsubscribe(headers("List-Unsubscribe-Post: List-Unsubscribe=One-Click")) == nil)
    }

    @Test func httpsIsPreferredToHTTP() {
        let found = ListUnsubscribe(headers("List-Unsubscribe: <http://a.example/>, <https://b.example/>"))
        #expect(found?.web?.host() == "b.example")
    }

    @Test func parserStoresIt() throws {
        let raw = Data("From: a@list.example\r\nList-Unsubscribe: <https://list.example/u>\r\nContent-Type: text/plain\r\n\r\nHi".utf8)
        #expect(try MimeParser.parse(raw).unsubscribe == ListUnsubscribe(web: URL(string: "https://list.example/u")))
        #expect(try MimeParser.parse(Data("From: a@list.example\r\n\r\nList-Unsubscribe: <https://list.example/u>".utf8)).unsubscribe == nil)
    }
}

@Suite("One-click conditions") struct OneClickTests {
    static let signature = "DKIM-Signature: v=1; a=rsa-sha256; d=list.example; s=s1;\n h=From:To:Subject:List-Unsubscribe:\n  List-Unsubscribe-Post; bh=x; b=y"
    static let offer = "List-Unsubscribe: <https://list.example/u?id=1>\nList-Unsubscribe-Post: List-Unsubscribe=One-Click"
    static let trace = "Received: by 2002:a05:6402:1::1 with SMTP id a1; Mon, 1 Dec 2025 10:00:00 -0800 (PST)\nReceived: from out.list.example (out.list.example. [192.0.2.1])\n by mx.google.com with ESMTPS id b2; Mon, 1 Dec 2025 10:00:00 -0800 (PST)"

    private func check(_ parts: String...) -> ListUnsubscribe.OneClick? { ListUnsubscribe(headers(parts.joined(separator: "\n")))?.oneClick }
    private func results(_ text: String) -> String { "Authentication-Results: mx.google.com;\n       \(text)" }

    @Test func validSignature() {
        #expect(check(Self.trace, results("dkim=pass header.i=@list.example header.s=s1 header.b=abc;\n spf=pass (google.com: domain of x) smtp.mailfrom=b@list.example"),
                      Self.signature, Self.offer) == .verified)
        // Another server of the same site wrote the results; a version follows its name.
        #expect(check("Received: from a by imap7.mail.example with LMTP", "Authentication-Results: mx2.mail.example 1; dkim=pass (2048-bit key) header.d=list.example",
                      Self.signature, Self.offer) == .verified)
        // Several fields of one server.
        #expect(check(Self.trace, results("spf=pass smtp.mailfrom=list.example"), results("dkim=pass header.d=list.example"), Self.signature, Self.offer) == .verified)
    }

    @Test func brokenOrForeignSignature() {
        #expect(check(Self.trace, results("dkim=fail header.i=@list.example"), Self.signature, Self.offer) == .unavailable)
        #expect(check(Self.trace, results("spf=pass smtp.mailfrom=list.example"), Self.signature, Self.offer) == .unavailable)
        // A valid signature, but of another domain, and it is not the one that covers the offer.
        #expect(check(Self.trace, results("dkim=pass header.d=relay.example"), Self.signature, Self.offer) == .unavailable)
        #expect(check(Self.trace, results("dkim=pass header.d=list.example"), Self.signature.replacingOccurrences(of: "List-Unsubscribe-Post", with: "Date"),
                      Self.offer) == .unavailable)
        #expect(check(Self.trace, results("dkim=pass header.d=list.example"), Self.offer) == .unavailable)
    }

    /// The sender wrote the results: they are not from the server that received the message.
    @Test func forgedResults() {
        #expect(check(Self.trace, "Authentication-Results: mx.attacker.example; dkim=pass header.d=list.example", Self.signature, Self.offer) == .unverified)
        #expect(check(Self.trace, results("dkim=fail header.d=list.example"), "Received: from x by mx.google.com with SMTP",
                      results("dkim=pass header.d=list.example"), Self.signature, Self.offer) == .unavailable)
        #expect(check("Received: from x by mx.co.uk with SMTP", "Authentication-Results: evil.co.uk; dkim=pass", Self.signature, Self.offer) == .unverified)
    }

    @Test func noResults() {
        #expect(check(Self.trace, Self.signature, Self.offer) == .unverified)
        // Some servers don't name themselves.
        #expect(check(Self.trace, "Authentication-Results: spf=pass smtp.mailfrom=x; dkim=pass header.d=list.example", Self.signature, Self.offer) == .unverified)
    }

    @Test(arguments: [
        ("<http://list.example/u>", "List-Unsubscribe=One-Click", false),
        ("<mailto:u@list.example>", "List-Unsubscribe=One-Click", false),
        ("<https://list.example/u>", "List-Unsubscribe=Two-Clicks", false),
        ("<https://192.168.1.1/u>", "List-Unsubscribe=One-Click", false),
        ("<https://[::1]/u>", "List-Unsubscribe=One-Click", false),
        ("<https://localhost/u>", "List-Unsubscribe=One-Click", false),
        ("<https://printer.local/u>", "List-Unsubscribe=One-Click", false),
        ("<https://me:secret@list.example/u>", "List-Unsubscribe=One-Click", false),
        ("<mailto:u@list.example>, <https://list.example/u>", "list-unsubscribe=one-click", true),
    ])
    func offers(_ links: String, _ post: String, _ isOffered: Bool) {
        let found = check(Self.trace, results("dkim=pass header.d=list.example"), Self.signature, "List-Unsubscribe: \(links)", "List-Unsubscribe-Post: \(post)")
        #expect(found == (isOffered ? .verified : .unavailable))
    }
}

@Suite("mailto: links") struct MailtoURLTests {
    private func emails(_ list: [ParsedAddress]?) -> [String]? { list?.map(\.email) }

    @Test func everyField() throws {
        let link = try #require(MailtoURL("MAILTO:ann@example.com,bob%2Ctwo@example.com?CC=c@example.com&bcc=d@example.com,e@example.com&to=f@example.com&subject=Caf%C3%A9%20100%25&body=Line%201%0D%0A%0D%0ALine%202"))
        #expect(emails(link.to) == ["ann@example.com", "bob,two@example.com", "f@example.com"])
        #expect(emails(link.cc) == ["c@example.com"])
        #expect(emails(link.bcc) == ["d@example.com", "e@example.com"])
        #expect(link.subject == "Café 100%")
        #expect(link.body == "Line 1\n\nLine 2")
        #expect(link.html == "<p>Line 1</p><p></p><p>Line 2</p>")
    }

    /// Examples of RFC 6068 and what other apps make.
    @Test func details() throws {
        #expect(MailtoURL("mailto:gorby%25kremvax@example.com")?.to.first?.email == "gorby%kremvax@example.com")
        #expect(MailtoURL("mailto:unlikely%3Faddress@example.com?blat=foop")?.to.first?.email == "unlikely?address@example.com")
        #expect(MailtoURL("mailto:a+b@example.com?subject=1+1")?.subject == "1+1")
        #expect(MailtoURL("mailto:a+b@example.com")?.to.first?.email == "a+b@example.com")
        #expect(MailtoURL("mailto:a@example.com?subject=x&amp;body=y")?.body == "y")
        #expect(MailtoURL("mailto:a@example.com?subject=%3D%3Futf-8%3FQ%3Fcaf%3DC3%3DA9%3F%3D")?.subject == "café")
        #expect(MailtoURL("mailto:?to=Ann%20Lee%20%3Cann@example.com%3E")?.to == [ParsedAddress(name: "Ann Lee", email: "ann@example.com")])
        #expect(MailtoURL("mailto:a@example.com,A@example.com?to=a@example.com")?.to.count == 1)
        #expect(MailtoURL("mailto:a@example.com?subject=50%&body=a%zzb%20c")?.subject == "50%")
        #expect(MailtoURL("mailto:a@example.com?subject=50%&body=a%zzb%20c")?.body == "a%zzb c")
        #expect(MailtoURL("mailto:a@example.com?subject=x#part")?.subject == "x")
        let empty = try #require(MailtoURL("mailto:"))
        #expect(empty.to.isEmpty && empty.subject.isEmpty && empty.html == nil)
        #expect(MailtoURL("https://example.com") == nil)
        #expect(MailtoURL("ann@example.com") == nil)
    }

    /// A link cannot set other headers, neither by name nor with a line break.
    @Test func unsafeFields() throws {
        let link = try #require(MailtoURL("mailto:a@example.com?from=x@example.com&attach=/etc/passwd&subject=Hi%0D%0ABcc:%20evil@example.com&body=%00ok%07"))
        #expect(link.subject == "Hi Bcc: evil@example.com")
        #expect(link.bcc.isEmpty)
        #expect(link.body == "ok")
        #expect(MailtoURL("mailto:a@example.com%0D%0ABcc:x@example.com")?.to.isEmpty == true)
    }
}
