import Foundation
import Synchronization
import Testing
import ZestCore
import ZestMime
@testable import ZestImap

private let servers = [FakeImapServer.everything, FakeImapServer.condStore, FakeImapServer.plain]

private func isServerError(_ status: Int) -> (any Error) -> Bool {
    { error in if case BackendError.server(status: let actual, _) = error { actual == status } else { false } }
}

@Suite struct ReadingTests {
    @Test func foldersWithRolesAndCounts() async throws {
        let mailbox = try await Mailbox { $0.addFolder("Work/Old") }
        let folders = try await mailbox.backend.listMailboxes()
        #expect(folders.map(\.name) == ["Inbox", "Drafts", "Sent", "Archive", "Trash", "Work", "Old"])
        #expect(folders.map(\.role) == [.inbox, .drafts, .sent, .archive, .trash, nil, nil])
        #expect(folders[0].totalCount == 3 && folders[0].unreadCount == 2)
        #expect(folders.last?.parentID == RemoteMailboxID("Work") && folders.allSatisfy { $0.kind == .folders })
        let capabilities = mailbox.backend.capabilities
        #expect(capabilities.syncScope == .mailbox && !capabilities.serverThreads && !capabilities.keepsSentCopy && !capabilities.customLabels
            && !capabilities.confirmsUnsent)
    }

    @Test(arguments: servers) func pagesNewestFirst(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities, count: 7)
        // Moved into the folder last, but the oldest by date
        mailbox.imap.add(mail("Ancient", sent: start), to: "INBOX", received: start)
        var token: PageToken?, subjects: [String] = [], dates: [Date] = []
        repeat {
            let page = try await mailbox.backend.page(of: .init("INBOX"), before: token, limit: 3)
            // A message that arrives while scrolling does not shift the pages
            if token == nil { mailbox.imap.add(mail("Late", sent: start.addingTimeInterval(9999)), to: "INBOX", received: start.addingTimeInterval(9999)) }
            subjects += page.headers.map(\.subject); dates += page.headers.map(\.date)
            token = page.nextToken
        } while token != nil
        #expect(subjects == (1...7).reversed().map { "Message \($0)" } + ["Ancient"])
        #expect(dates == dates.sorted(by: >))
        #expect(try await mailbox.backend.page(of: .init("Work"), before: nil, limit: 3).headers.isEmpty)
    }

    @Test func badPageRequests() async throws {
        let mailbox = try await Mailbox()
        let first = try await mailbox.backend.page(of: .init("INBOX"), before: nil, limit: 1)
        await #expect(performing: { _ = try await mailbox.backend.page(of: .init("INBOX"), before: PageToken("junk"), limit: 1) }, throws: isServerError(400))
        await #expect(throws: BackendError.notFound) { _ = try await mailbox.backend.page(of: .init("Nowhere"), before: nil, limit: 1) }
        mailbox.imap.resetValidity("INBOX")
        await #expect(performing: { _ = try await mailbox.backend.page(of: .init("INBOX"), before: first.nextToken, limit: 1) }, throws: isServerError(400))
    }

    @Test func headerDetails() async throws {
        let mailbox = try await Mailbox(count: 0)
        let raw = """
        From: "Doe, Jane" <jane@example.com>
        To: Me <me@example.com>, bob@example.com
        Cc: carol@example.com
        Subject: =?UTF-8?B?0J/RgNC40LLQtdGC?=
        Date: \(rfcDate(start.addingTimeInterval(86400 * 365)))
        Message-ID: <m1@example.com>
        MIME-Version: 1.0
        Content-Type: multipart/mixed; boundary="b"

        --b
        Content-Type: text/plain; charset=koi8-r
        Content-Transfer-Encoding: base64

        8NLJ18XULCDNydI=
        --b
        Content-Type: application/pdf
        Content-Disposition: attachment; filename="a.pdf"
        Content-Transfer-Encoding: base64

        AAAA
        --b--
        """
        mailbox.imap.add(raw, to: "INBOX", flags: ["\\Draft"], received: start)
        let header = try #require(try await mailbox.backend.page(of: .init("INBOX"), before: nil, limit: 5).headers.first)
        #expect(header.from == [EmailAddress(name: "Doe, Jane", email: "jane@example.com")])
        #expect(header.to == [EmailAddress(name: "Me", email: "me@example.com"), EmailAddress(email: "bob@example.com")])
        #expect(header.cc == [EmailAddress(email: "carol@example.com")] && header.subject == "Привет")
        #expect(header.preview == "Привет, мир" && header.hasAttachments && header.isDraft)
        #expect(header.date == start, "the sender's clock is a year ahead")
        #expect(header.size == mailbox.imap.messages(in: "INBOX")[0].raw.count)
    }

    @Test func rawMessage() async throws {
        let mailbox = try await Mailbox()
        #expect(try await mailbox.backend.fetchRaw(mailbox.id(2)) == mailbox.imap.messages(in: "INBOX")[1].raw)
        #expect(mailbox.imap.messages(in: "INBOX")[0].flags.isEmpty, "reading does not mark as read")
        for id in [mailbox.id(99), RemoteMessageID("junk"), RemoteMessageID("INBOX:1:1"), RemoteMessageID("Nowhere:1:1")] {
            await #expect(throws: BackendError.notFound) { _ = try await mailbox.backend.fetchRaw(id) }
        }
    }

    /// On different connections, so that one does not wait for the other.
    @Test func messagesInAdvanceDoNotHoldTheOpenedOne() async throws {
        let mailbox = try await Mailbox()
        let backend = mailbox.backend, first = mailbox.id(1)
        let entered = Mutex(false), leave = Mutex(false)
        let busy = Task {
            try await backend.connections.background.run { _ in
                entered.withLock { $0 = true }
                while !leave.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
            }
        }
        try await eventually { entered.withLock { $0 } }
        let ahead = Task { try await backend.fetchRaw(first, urgency: .ahead) }
        #expect(try await backend.fetchRaw(mailbox.id(2)) == mailbox.imap.messages(in: "INBOX")[1].raw)
        leave.withLock { $0 = true }
        try await busy.value
        #expect(try await ahead.value == mailbox.imap.messages(in: "INBOX")[0].raw)
    }

    @Test func largeMessageArrivesWhole() async throws {
        let mailbox = try await Mailbox(count: 0)
        let text = (0..<60_000).map { "line \($0) of a long message" }.joined(separator: "\n")
        let uid = mailbox.imap.add(mail("Big", text: text), to: "INBOX")
        #expect(try await mailbox.backend.fetchRaw(mailbox.id(uid)) == mailbox.imap.messages(in: "INBOX")[0].raw)
        // For the preview only the beginning is read
        mailbox.imap.clearLog()
        #expect(try await mailbox.backend.fetchHeaders([mailbox.id(uid)]).first?.preview.hasPrefix("line 0 of a long message") == true)
        #expect(mailbox.imap.commands.contains { $0.contains("<0.2048>") })
    }

    @Test func headersInRequestedOrder() async throws {
        let mailbox = try await Mailbox()
        mailbox.imap.add(mail("Filed"), to: "Work")
        let ids = [mailbox.id(1, in: "Work"), mailbox.id(3), mailbox.id(77), mailbox.id(1), RemoteMessageID("junk")]
        #expect(try await mailbox.backend.fetchHeaders(ids).map(\.subject) == ["Filed", "Message 3", "Message 1"])
        #expect(try await mailbox.backend.fetchHeaders([]).isEmpty)
    }

    @Test func refusedPasswordIsNotRepeated() async throws {
        let mailbox = try await Mailbox()
        mailbox.imap.password = "changed"
        for _ in 0..<3 {
            await #expect(throws: BackendError.authenticationRequired) { _ = try await mailbox.backend.listMailboxes() }
        }
        #expect(mailbox.imap.commands.filter { $0 == "LOGIN" }.count == 1)
    }

    @Test func connectingIsRepeated() async throws {
        let mailbox = try await Mailbox()
        for _ in 0..<2 { mailbox.imap.plan(.dropBefore, on: "CONNECT") }
        #expect(try await mailbox.backend.listMailboxes().count == 6)
        #expect(mailbox.imap.connectionCount == 3)
    }
}

@Suite struct MutationTests {
    @Test(arguments: servers) func flags(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        try await mailbox.backend.apply(.setRead([mailbox.id(1), mailbox.id(3), mailbox.id(50)], true))
        try await mailbox.backend.apply(.setFlagged([mailbox.id(1)], true))
        try await mailbox.backend.apply(.setRead([mailbox.id(2)], false))
        #expect(mailbox.imap.messages(in: "INBOX").map(\.flags) == [["\\Seen", "\\Flagged"], [], ["\\Seen"]])
    }

    @Test(arguments: servers) func moves(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities, count: 4)
        try await mailbox.backend.apply(.archive([mailbox.id(1)]))
        try await mailbox.backend.apply(.trash([mailbox.id(2)]))
        try await mailbox.backend.apply(.move([mailbox.id(3)], to: .init("Work")))
        // Repeats and foreign ids do nothing
        try await mailbox.backend.apply(.archive([mailbox.id(1), RemoteMessageID("INBOX:5:4")]))
        #expect(mailbox.subjects("INBOX") == ["Message 4"] && mailbox.subjects("Archive") == ["Message 1"])
        #expect(mailbox.subjects("Trash") == ["Message 2"] && mailbox.subjects("Work") == ["Message 3"])
        #expect(mailbox.imap.messages(in: "Trash")[0].flags == ["\\Seen"])
        await #expect(throws: BackendError.notFound) { try await mailbox.backend.apply(.move([mailbox.id(4)], to: .init("Nowhere"))) }
        await #expect(performing: { try await mailbox.backend.apply(.addToMailbox([mailbox.id(4)], .init("Work"))) }, throws: isServerError(400))
    }

    /// The answer to the move was lost: the repeat must not make a second copy.
    @Test(arguments: servers) func lostAnswer(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        mailbox.imap.plan(.dropAfter, on: capabilities.contains("MOVE") ? "UID MOVE" : "UID STORE")
        try await mailbox.backend.apply(.archive([mailbox.id(1)]))
        #expect(mailbox.subjects("Archive") == ["Message 1"] && mailbox.subjects("INBOX") == ["Message 2", "Message 3"])
    }

    @Test func originalsLeftByTheServer() async throws {
        let mailbox = try await Mailbox { $0.moveLeavesOriginals = true }
        try await mailbox.backend.apply(.archive([mailbox.id(1)]))
        #expect(mailbox.subjects("Archive") == ["Message 1"] && mailbox.subjects("INBOX") == ["Message 2", "Message 3"])
    }

    @Test(arguments: servers) func deletesPermanently(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        #expect(mailbox.backend.capabilities.deletesPermanently)
        for key in 1...3 { mailbox.imap.add(mail("Old \(key)"), to: "Trash") }
        let gone = Mutation.deletePermanently([mailbox.id(1, in: "Trash"), mailbox.id(3, in: "Trash")])
        try await mailbox.backend.apply(gone)
        // A repeat and messages that are no longer there do nothing
        try await mailbox.backend.apply(gone)
        #expect(mailbox.subjects("Trash") == ["Old 2"] && mailbox.subjects("INBOX").count == 3)
        await #expect(performing: { try await mailbox.backend.apply(.relabel([mailbox.id(1)], add: [.init("Work")], remove: [])) },
                      throws: isServerError(400))
    }

    /// Without UIDPLUS a plain EXPUNGE would delete what another client has marked.
    @Test func othersMarkedMessagesSurvive() async throws {
        let mailbox = try await Mailbox(FakeImapServer.plain)
        mailbox.imap.setFlags(["\\Deleted"], 2, in: "INBOX")
        try await mailbox.backend.apply(.archive([mailbox.id(1)]))
        #expect(mailbox.subjects("INBOX") == ["Message 1", "Message 2", "Message 3"])
        #expect(try await mailbox.backend.page(of: .init("INBOX"), before: nil, limit: 9).headers.map(\.subject) == ["Message 3"])
        #expect(mailbox.subjects("Archive") == ["Message 1"])
    }

    @Test func refusalIsReported() async throws {
        let mailbox = try await Mailbox()
        mailbox.imap.plan(.refuse("[OVERQUOTA] Mailbox is full"), on: "UID MOVE")
        await #expect(throws: BackendError.self) { try await mailbox.backend.apply(.archive([mailbox.id(1)])) }
        #expect(mailbox.subjects("INBOX").count == 3)
    }
}

@Suite struct SearchTests {
    private func filled(_ capabilities: [String] = FakeImapServer.everything) async throws -> Mailbox {
        let mailbox = try await Mailbox(capabilities, count: 0)
        func add(_ subject: String, _ folder: String, _ minutes: Double, from: String = "Ann <ann@example.com>", text: String = "Hello") {
            let date = start.addingTimeInterval(minutes * 60)
            mailbox.imap.add(mail(subject, from: from, sent: date, text: text), to: folder, received: date)
        }
        add("Big invoice", "INBOX", 1)
        add("Invoice from Bob", "Archive", 3, from: "bob@example.com")
        add("Other", "Work", 2, text: "the invoice is attached")
        add("Deleted invoice", "Trash", 4)
        add("Счёт за октябрь", "INBOX", 5)
        return mailbox
    }

    private func subjects(_ mailbox: Mailbox, _ query: RemoteQuery) async throws -> [String] {
        try await mailbox.backend.fetchHeaders(try await mailbox.backend.search(query, page: nil).ids).map(\.subject)
    }

    @Test(arguments: servers) func everywhereNewestFirst(_ capabilities: [String]) async throws {
        let mailbox = try await filled(capabilities)
        #expect(try await subjects(mailbox, RemoteQuery(text: "invoice")) == ["Invoice from Bob", "Other", "Big invoice"])
        #expect(try await subjects(mailbox, RemoteQuery(text: "big invoice")) == ["Big invoice"])
        #expect(try await subjects(mailbox, RemoteQuery(text: "\"invoice is\"")) == ["Other"])
        #expect(try await subjects(mailbox, RemoteQuery(text: "счёт")) == ["Счёт за октябрь"])
        #expect(try await subjects(mailbox, RemoteQuery(text: "nothing like this")) == [])
        #expect(try await subjects(mailbox, RemoteQuery(text: "  ")) == [])
    }

    @Test func folderAndPerson() async throws {
        let mailbox = try await filled()
        #expect(try await subjects(mailbox, RemoteQuery(text: "invoice", mailbox: .init("Trash"))) == ["Deleted invoice"])
        let bob = RemoteQuery.Participant(email: "bob@example.com", role: .from)
        #expect(try await subjects(mailbox, RemoteQuery(text: "invoice", participant: bob)) == ["Invoice from Bob"])
        let with = RemoteQuery.Participant(email: "ann@example.com", role: .with)
        #expect(try await subjects(mailbox, RemoteQuery(text: "", participant: with)) == ["Счёт за октябрь", "Other", "Big invoice"])
        await #expect(throws: BackendError.notFound) { _ = try await mailbox.backend.search(RemoteQuery(text: "x", mailbox: .init("Nowhere")), page: nil) }
    }

    @Test func resultPages() async throws {
        let mailbox = try await Mailbox(count: 120)
        var page = try await mailbox.backend.search(RemoteQuery(text: "Hello"), page: nil)
        var ids = page.ids, pages = 1
        while let token = page.nextToken {
            page = try await mailbox.backend.search(RemoteQuery(text: "Hello"), page: token)
            ids += page.ids; pages += 1
        }
        #expect(pages == 3 && ids == (1...120).reversed().map { mailbox.id($0) })
        await #expect(performing: { _ = try await mailbox.backend.search(RemoteQuery(text: "Hello"), page: PageToken("old:50")) }, throws: isServerError(400))
    }

    @Test func conditions() async throws {
        let mailbox = try await Mailbox(count: 0)
        func add(_ subject: String, _ folder: String = "INBOX", day: Double, from: String = "Ann Lee <ann@example.com>", flags: Set<String> = [], extra: String = "", text: String = "Hello") {
            let date = start.addingTimeInterval(day * 86400)
            mailbox.imap.add(mail(subject, from: from, sent: date, extra: extra, text: text), to: folder, flags: flags, received: date)
        }
        add("Read", day: 10, flags: ["\\Seen"])
        add("Starred", day: 20, from: "Bob <bob@example.com>", flags: ["\\Flagged"])
        add("Filed", "Work", day: 30, flags: ["\\Seen"], text: "secret word")
        add("Thrown", "Trash", day: 40)
        func found(_ tests: SearchCondition..., text: String = "", mailboxes: [String] = [], excluded: [String] = []) async throws -> [String] {
            try await subjects(mailbox, RemoteQuery(text: text, conditions: tests, mailboxes: mailboxes.map { .init($0) }, excludedMailboxes: excluded.map { .init($0) }))
        }
        #expect(try await found(.init(.isUnread)) == ["Starred"])
        #expect(try await found(.init(.isUnread, isNegated: true)) == ["Filed", "Read"])
        #expect(try await found(.init(.isFlagged)) == ["Starred"])
        #expect(try await found(.init(.person(["ann lee", "nobody"], .from))) == ["Filed", "Read"])
        #expect(try await found(.init(.person(["ann"], .with), isNegated: true)) == ["Starred"])
        #expect(try await found(.init(.subject("starr"))) == ["Starred"])
        #expect(try await found(.init(.subject("starr"), isNegated: true)) == ["Filed", "Read"])
        #expect(try await found(.init(.text("secret"), isNegated: true)) == ["Starred", "Read"])
        #expect(try await found(.init(.isUnread, isNegated: true), text: "secret") == ["Filed"])
        // Places.
        #expect(try await found(mailboxes: ["Trash"]) == ["Thrown"])
        #expect(try await found(mailboxes: ["Trash", "Work"]) == [])
        #expect(try await found(.init(.isUnread, isNegated: true), excluded: ["Work"]) == ["Read"])
        // Dates are approximate, but never lose anything.
        let middle = start.addingTimeInterval(20 * 86400)
        #expect(try await found(.init(.date(from: middle, until: nil))) == ["Filed", "Starred"])
        #expect(try await found(.init(.date(from: nil, until: middle.addingTimeInterval(1)))) == ["Starred", "Read"])
        #expect(try await found(.init(.date(from: middle, until: middle.addingTimeInterval(86400)))) == ["Starred"])
        #expect(try await found(.init(.date(from: middle, until: middle.addingTimeInterval(86400)), isNegated: true)) == ["Filed", "Starred", "Read"])
    }

    @Test func criteria() {
        func keys(_ test: SearchCondition.Test, not isNegated: Bool = false) -> ImapSearch? { SearchTerms.criterion(.init(test, isNegated: isNegated)) }
        #expect(keys(.person(["ann", "bob"], .to)) == .or(.to("ann"), .to("bob")))
        #expect(keys(.person(["ann"], .with), not: true) == .not(.or(.from("ann"), .or(.to("ann"), .cc("ann")))))
        #expect(keys(.person(["a\nb"], .cc)) == .cc("a b"))
        #expect(keys(.isFlagged, not: true) == .unflagged)
        // What the server cannot answer is left to the app.
        #expect(keys(.hasAttachment, not: true) == nil)
        #expect(keys(.filename("pdf"), not: true) == nil)
        #expect(keys(.filename("pdf")) == keys(.hasAttachment))
        #expect(keys(.local(.vip)) == nil && keys(.local(.invitation), not: true) == nil)
        #expect(SearchTerms.criteria(RemoteQuery(text: "")) == nil)
        #expect(SearchTerms.criteria(RemoteQuery(text: "", mailbox: .init("Work"))) == nil)
        #expect(SearchTerms.criteria(RemoteQuery(text: "", mailboxes: [.init("Work")]))?.exact == .all)
        let mixed = SearchTerms.criteria(RemoteQuery(text: "big report", conditions: [.init(.isUnread)]))
        #expect(mixed == .init(exact: .and([.text("big"), .text("report"), .unseen]), simple: .text("report")))
    }

    @Test func refusedQueryIsSimplified() async throws {
        let mailbox = try await filled()
        mailbox.imap.plan(.refuse("too complex"), on: "UID SEARCH")
        #expect(try await subjects(mailbox, RemoteQuery(text: "invoice")) == ["Invoice from Bob", "Other", "Big invoice"])
    }
}

@Suite struct SendingTests {
    private func letter(_ id: String = "out-1@example.com", bcc: Bool = true) throws -> Data {
        var message = OutgoingMessage(from: ParsedAddress(name: "Me", email: "me@example.com"), messageID: id)
        message.to = [ParsedAddress(name: "Ann", email: "ann@example.com")]
        message.cc = [ParsedAddress(name: nil, email: "Bob@example.com"), ParsedAddress(name: nil, email: "ANN@example.com")]
        if bcc { message.bcc = [ParsedAddress(name: nil, email: "secret@example.com")] }
        message.subject = "Hi"
        message.html = "<p>Text</p><p>.</p>"
        message.extraHeaders = [(OutgoingHeader.id, "<\(id)>")]
        return MessageComposer.compose(message)
    }

    @Test(arguments: servers) func sendsAndKeepsCopy(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let id = try await mailbox.backend.send(letter(), replyingTo: nil)
        let sent = try #require(mailbox.smtp.messages.first)
        #expect(sent.from == "me@example.com" && sent.to == ["ann@example.com", "Bob@example.com", "secret@example.com"])
        let text = String(decoding: sent.data, as: UTF8.self)
        #expect(!text.contains("secret@"), "recipients must not see the hidden ones")
        // By lines: a random MIME boundary can contain "bcc"
        #expect(!text.split(whereSeparator: \.isNewline).contains { $0.lowercased().hasPrefix("bcc") })
        let copy = try #require(mailbox.imap.messages(in: "Sent").first)
        #expect(copy.flags == ["\\Seen"] && String(decoding: copy.raw, as: UTF8.self).contains("secret@"))
        #expect(id == mailbox.id(1, in: "Sent"))
        #expect(try await mailbox.backend.findSent(rfcMessageID: "out-1@example.com") == id)
        #expect(try await mailbox.backend.findSent(rfcMessageID: "other@example.com") == nil)
    }

    /// The message is accepted, so nothing that happens to the copy may look like a failed sending.
    @Test func copyIsSavedLater() async throws {
        let mailbox = try await Mailbox()
        for _ in 0..<2 { mailbox.imap.plan(.refuse("not now"), on: "APPEND") }
        _ = try await mailbox.backend.send(letter(), replyingTo: nil)
        #expect(mailbox.smtp.messages.count == 1 && mailbox.imap.messages(in: "Sent").isEmpty)
        #expect(try await mailbox.backend.findSent(rfcMessageID: "out-1@example.com") != nil)
        _ = try await mailbox.backend.listMailboxes()
        #expect(mailbox.imap.messages(in: "Sent").isEmpty)
        _ = try await mailbox.backend.listMailboxes()
        #expect(mailbox.imap.messages(in: "Sent").count == 1)
        _ = try await mailbox.backend.listMailboxes()
        #expect(mailbox.imap.messages(in: "Sent").count == 1 && mailbox.smtp.messages.count == 1)
    }

    @Test(arguments: servers) func copyOnRequestIsSavedOnce(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        mailbox.imap.plan(.refuse("Over quota"), on: "APPEND")
        await #expect(performing: { try await mailbox.backend.saveSentCopy(letter()) }, throws: isServerError(500))
        #expect(mailbox.imap.messages(in: "Sent").isEmpty)
        try await mailbox.backend.saveSentCopy(letter())
        let copy = try #require(mailbox.imap.messages(in: "Sent").first)
        #expect(copy.flags == ["\\Seen"] && String(decoding: copy.raw, as: UTF8.self).contains("secret@"))

        // Another launch does not remember the copy and finds it on the server
        let next = ImapBackend(credentials: mailbox.backend.credentials,
                               transport: SwiftMailTransport(allowsPlainText: true, commandTimeout: 5), timing: Mailbox.timing())
        try await next.saveSentCopy(letter())
        #expect(mailbox.imap.messages(in: "Sent").count == 1 && mailbox.smtp.messages.isEmpty)
    }

    @Test func copyAfterSendingAsksNothing() async throws {
        let mailbox = try await Mailbox()
        _ = try await mailbox.backend.send(letter(), replyingTo: nil)
        mailbox.imap.clearLog()
        try await mailbox.backend.saveSentCopy(letter())
        #expect(mailbox.imap.commands.isEmpty && mailbox.imap.messages(in: "Sent").count == 1)
    }

    @Test func gmailKeepsItsOwnCopies() async throws {
        let mailbox = try await Mailbox()
        var settings = mailbox.settings
        settings.imapHost = "imap.gmail.com"
        let backend = ImapBackend(credentials: ImapCredentials(email: "me@example.com", secret: .password("x"), settings: settings),
                                  transport: NoSubmission(error: ImapFailure.unreachable), timing: Mailbox.timing())
        #expect(backend.capabilities.keepsSentCopy)
        try await backend.saveSentCopy(letter())
    }

    @Test func lostAppendAnswerDoesNotDuplicateTheCopy() async throws {
        let mailbox = try await Mailbox()
        mailbox.imap.plan(.dropAfter, on: "APPEND")
        _ = try await mailbox.backend.send(letter(), replyingTo: nil)
        #expect(mailbox.imap.messages(in: "Sent").count == 1)
    }

    @Test func failures() async throws {
        let mailbox = try await Mailbox()
        func send() async throws { _ = try await mailbox.backend.send(letter(), replyingTo: nil) }

        mailbox.smtp.refusedRecipients = ["Bob@example.com": "550 5.1.1 No such user"]
        await #expect(performing: { try await send() }, throws: isServerError(422))
        mailbox.smtp.refusedRecipients = ["Bob@example.com": "451 4.7.1 Greylisted"]
        await #expect { try await send() } throws: { if case BackendError.rateLimited = $0 { true } else { false } }
        mailbox.smtp.refusedRecipients = [:]
        mailbox.smtp.afterData = .reply("554 5.7.1 Looks like spam")
        await #expect(performing: { try await send() }, throws: isServerError(422))
        #expect(mailbox.smtp.messages.isEmpty)

        // Whether it was accepted is unknown: neither "sent" nor "not sent"
        mailbox.smtp.afterData = .drop
        await #expect(performing: { try await send() }, throws: isServerError(0))

        mailbox.smtp.password = "changed"
        await #expect(throws: BackendError.authenticationRequired) { try await send() }
        #expect(mailbox.imap.messages(in: "Sent").isEmpty)
    }

    /// Nothing was transmitted, and that must not look like an unknown outcome.
    @Test func brokenSubmissionServerMeansNotSent() async throws {
        let mailbox = try await Mailbox()
        for failure in [ImapFailure.tls, .untrustedCertificate, .notMailServer, .malformed, .refused("Go away")] {
            let backend = ImapBackend(credentials: mailbox.backend.credentials, transport: NoSubmission(error: failure), timing: Mailbox.timing())
            await #expect(throws: NotSentError.self) { _ = try await backend.send(letter(), replyingTo: nil) }
        }
        for error in [ImapFailure.unreachable, CancellationError()] as [any Error] {
            let backend = ImapBackend(credentials: mailbox.backend.credentials, transport: NoSubmission(error: error), timing: Mailbox.timing())
            await #expect(throws: BackendError.offline) { _ = try await backend.send(letter(), replyingTo: nil) }
        }
    }

    @Test func mechanisms() async throws {
        let mailbox = try await Mailbox()
        mailbox.smtp.mechanisms = "LOGIN"
        _ = try await mailbox.backend.send(letter(), replyingTo: nil)
        #expect(mailbox.smtp.messages.count == 1 && mailbox.smtp.commands.contains("AUTH LOGIN"))
    }

    @Test func noRecipients() async throws {
        let mailbox = try await Mailbox()
        await #expect(performing: { _ = try await mailbox.backend.send(Data("Subject: x\r\n\r\nHi".utf8), replyingTo: nil) }, throws: isServerError(400))
        #expect(mailbox.smtp.connectionCount == 0)
    }

    @Test(arguments: servers) func drafts(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let first = try await mailbox.backend.saveDraft(letter("d1@example.com"), replacing: nil, replyingTo: nil)
        let second = try await mailbox.backend.saveDraft(letter("d1@example.com"), replacing: first, replyingTo: nil)
        #expect(first != second)
        let drafts = mailbox.imap.messages(in: "Drafts")
        #expect(drafts.map(\.uid) == [2] && drafts[0].flags == ["\\Draft", "\\Seen"])
        #expect(try await mailbox.backend.fetchHeaders([second]).first?.isDraft == true)
        try await mailbox.backend.deleteDraft(second)
        try await mailbox.backend.deleteDraft(second)
        #expect(mailbox.imap.messages(in: "Drafts").isEmpty)
    }

    @Test func bytesAreNotDamaged() {
        let raw = Data("Bcc: a@x\r\n b@x\r\nSubject: S\r\nBCC: c@x\r\n\r\nBcc: stays\n".utf8)
        #expect(String(decoding: OutgoingBytes.withoutBcc(raw), as: UTF8.self) == "Subject: S\r\n\r\nBcc: stays\r\n")
        #expect(OutgoingBytes.messageID(Data("Message-ID: <a@x>\r\nx-zestmail-id:\r\n <b@x>\r\n\r\n".utf8)) == "b@x")
    }
}

private struct NoSubmission: ImapTransport {
    var error: any Error
    func openMailbox(_ credentials: ImapCredentials) async throws -> any ImapSession { throw error }
    func openSubmission(_ credentials: ImapCredentials) async throws -> any SmtpSession { throw error }
}
