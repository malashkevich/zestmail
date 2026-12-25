import Foundation
import GRDB
import Testing
import ZestCore
@testable import ZestStore

private let me = EmailAddress(name: "Me", email: "me@example.com"), bob = EmailAddress(name: "Bob", email: "Bob@Example.com")
private let bobHome = EmailAddress(name: "Bob", email: "bob@home.example"), eve = EmailAddress(name: "Eve", email: "xbob@example.com")

private func letter(_ id: String, _ from: EmailAddress, to: [EmailAddress] = [me], cc: [EmailAddress] = [], at date: TimeInterval,
                    in mailbox: String = "inbox", refs: [String] = [], files: Bool = false, draft: Bool = false) -> RemoteHeader {
    var header = header(id, in: [mailbox], date: date, subject: id, refs: refs, from: from)
    header.to = to; header.cc = cc; header.hasAttachments = files; header.isDraft = draft
    return header
}

private extension Box {
    func id(_ remote: String) async throws -> MessageID { try #require(try await store.localIDs([.init(remote)], account: account).first) }

    func download(_ remote: String, files: [(String, String)], inline: Bool = false) async throws {
        let parts = files.enumerated().map { index, file in
            BodyContent.Part(id: "\(index + 1)", filename: file.0, mimeType: file.1, contentID: nil, isInline: inline, data: Data("12345".utf8))
        }
        try await store.saveBody(raw: Data("raw".utf8), content: BodyContent(html: nil, text: "x", searchText: "x", preview: "x", parts: parts),
                                 message: id(remote), account: account)
    }
}

@Suite struct PersonTests {
    @Test(arguments: [ContainerKind.labels, .folders]) func conversationsOfEveryAddress(kind: ContainerKind) async throws {
        let box = try await makeBox(kind)
        try await box.changes([
            letter("a", bob, at: 100), letter("b", me, to: [bobHome], at: 200), letter("c", eve, at: 300), letter("d", eve, cc: [bob], at: 400),
            letter("a2", me, to: [bob], at: 500, refs: ["a@x"]), letter("t", bob, at: 600, in: "trash"), letter("draft", me, to: [bob], at: 700, draft: true),
        ])
        let emails = ["bob@example.com", "bob@home.example", " BOB@example.com "]
        let found = try await box.store.conversations(with: emails).fetch().map(\.row.subject)
        // One of a conversation, the latest; an address that only contains his is somebody else's.
        #expect(kind == .folders ? found == ["a2", "d", "b"] : Set(found).isSuperset(of: ["d", "b"]))
        #expect(try await box.store.conversations(with: ["bob@home.example"]).fetch().map(\.row.subject) == ["b"])
        #expect(try await box.store.conversations(with: emails, limit: 1).fetch().count == 1)
        #expect(try await box.store.conversations(with: []).fetch().isEmpty)
        let summary = try await box.store.summary(ofPerson: emails).fetch()
        #expect(summary.received == 1 && summary.sent == 2, "somebody else’s message to both is neither")
        #expect(summary.firstDate == Date(timeIntervalSince1970: 100) && summary.lastDate == Date(timeIntervalSince1970: 500))
        if kind == .folders { #expect(summary.conversationCount == 3) }
        #expect(try await box.store.summary(ofPerson: ["nobody@example.com"]).fetch() == PersonSummary())
    }

    @Test func acrossAccountsAMessageCountsOnce() async throws {
        let box = try await makeBox(.folders), other = try await makeBox(.folders, store: box.store, email: "me@home.example")
        let home = EmailAddress(email: "me@home.example")
        try await box.changes([letter("one", bob, to: [me, home], at: 100), letter("two", bob, at: 200)])
        try await other.changes([letter("one", bob, to: [me, home], at: 100), letter("three", home, to: [bob], at: 300)])
        let summary = try await box.store.summary(ofPerson: ["bob@example.com"]).fetch()
        #expect(summary.received == 2 && summary.sent == 1)
        let found = try await box.store.conversations(with: ["bob@example.com"]).fetch()
        #expect(Set(found.map(\.accountID)) == [box.account, other.account])
    }

    @Test func replyTimeIsTheMedianOfNamedAnswers() async throws {
        let box = try await makeBox(.folders)
        var mail: [RemoteHeader] = []
        for (index, hours) in [1.0, 2, 50].enumerated() {
            let day = Double(index + 1) * 1_000_000
            mail.append(letter("q\(index)", me, to: [bob], at: day))
            mail.append(letter("r\(index)", bob, at: day + hours * 3600, refs: ["q\(index)@x"]))
        }
        // Just another message in time is not an answer.
        mail.append(letter("news", bob, at: 5_000_000))
        try await box.changes(Array(mail.prefix(4)))
        #expect(try await box.store.summary(ofPerson: ["bob@example.com"]).fetch().theirReplyTime == nil, "two answers are not a habit")
        try await box.changes(mail)
        let summary = try await box.store.summary(ofPerson: ["bob@example.com"]).fetch()
        #expect(summary.theirReplyTime == 2 * 3600 && summary.ownReplyTime == nil)
    }

    @Test func addressesFollowTheMessage() async throws {
        let box = try await makeBox(.labels)
        try await box.changes([letter("a", bob, at: 100)])
        try await box.changes([letter("a", eve, at: 100)])
        #expect(try await box.store.conversations(with: ["bob@example.com"]).fetch().isEmpty)
        #expect(try await box.store.conversations(with: ["xbob@example.com"]).fetch().count == 1)
        try await box.changes(removing: ["a"])
        let left = try await box.store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message_person") }
        #expect(left == 0)
    }

    @Test func files() async throws {
        let box = try await makeBox(.folders)
        try await box.changes([
            letter("in", bob, at: 100, files: true), letter("out", me, to: [bob], at: 200, files: true), letter("other", eve, cc: [bob], at: 300, files: true),
            letter("waiting", bob, at: 400, files: true), letter("picture", bob, at: 500, files: true), letter("invite", bob, at: 600, files: true),
        ])
        try await box.download("in", files: [("Plan.pdf", "application/pdf"), ("Notes.txt", "text/plain")])
        try await box.download("out", files: [("Answer.pdf", "application/pdf")])
        try await box.download("other", files: [("Theirs.pdf", "application/pdf")])
        try await box.download("picture", files: [("logo.png", "image/png")], inline: true)
        try await box.download("invite", files: [("invite.ics", "text/calendar")])
        let found = try await box.store.files(withPerson: ["bob@example.com"]).fetch()
        #expect(found.files.map(\.attachment.filename) == ["Answer.pdf", "Plan.pdf", "Notes.txt"])
        #expect(found.files.map(\.isReceived) == [false, true, true])
        #expect(found.count == 3 && found.messagesNotDownloaded == 1)
        #expect(found.files.allSatisfy { exists($0.attachment.fileURL) && $0.attachment.size == 5 })
        let out = try await box.id("out")
        #expect(found.files.first?.messageID == out)
        let short = try await box.store.files(withPerson: ["bob@example.com"], limit: 1).fetch()
        #expect(short.files.count == 1 && short.count == 3)
    }

    @Test func meetingsOfAllAccounts() async throws {
        let box = try await makeBox(.labels), other = try await makeBox(.labels, store: box.store, email: "me@home.example")
        let now = Date(timeIntervalSince1970: 1_750_000_000), hour: TimeInterval = 3600, day = 24 * hour
        func event(_ id: String, _ start: TimeInterval, with people: [String], organizer: String? = nil, rule: [String] = [], uid: String? = nil,
                   status: EventStatus = .confirmed) -> RemoteEvent {
            var event = RemoteEvent(id: .init(id), title: id, time: .timed(start: now + start, end: now + start + hour, timeZone: nil), recurrence: rule)
            event.attendees = people.map { EventAttendee(email: $0) }
            event.organizer = organizer.map { EmailAddress(email: $0) }
            event.iCalUID = uid; event.status = status
            return event
        }
        func fill(_ box: Box, _ events: [RemoteEvent]) async throws {
            try await box.store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", isPrimary: true)], account: box.account)
            let calendar = try #require(try await box.store.calendarsToSync(of: box.account).first)
            try await box.store.apply(CalendarChanges(upserts: events, nextCursor: SyncCursor(rawValue: Data())), to: calendar.id, replacing: true)
        }
        try await fill(box, [event("Past", -2 * day, with: ["Bob@example.com"]), event("Soon", 2 * day, with: ["bob@home.example"], uid: "u1"),
                             event("Someone", day, with: ["xbob@example.com"]), event("Off", day, with: ["bob@example.com"], status: .cancelled),
                             event("Far", 400 * day, with: ["bob@example.com"])])
        try await fill(other, [event("Soon", 2 * day, with: ["bob@home.example"], uid: "u1"), event("His", day, with: [], organizer: "bob@example.com"),
                               event("Weekly", -10 * day, with: ["bob@example.com"], rule: ["RRULE:FREQ=WEEKLY;COUNT=3"])])
        let found = try await box.store.meetings(withPerson: ["bob@example.com", "bob@home.example"], now: now, zone: .gmt).fetch()
        #expect(found.upcoming.map(\.title) == ["His", "Soon", "Weekly"])
        #expect(found.past.map(\.title) == ["Past", "Weekly", "Weekly"])
        #expect(Set((found.upcoming + found.past).map(\.account)) == [box.account, other.account])
    }

    @Test func noteOfSomebodyWhoIsNotAContact() async throws {
        let box = try await makeBox(), store = box.store, emails = ["bob@example.com", "bob@home.example"]
        try await store.setNote("Likes tea", aboutPerson: [bob.email])
        #expect(try await store.note(aboutPerson: emails).fetch() == "Likes tea")
        try await store.setNote("Likes coffee", aboutPerson: emails.reversed())
        #expect(try await store.note(aboutPerson: emails).fetch() == "Likes coffee")
        #expect(try await store.note(aboutPerson: ["xbob@example.com"]).fetch() == "")
        // The contact takes the note over.
        let contact = try await store.addContact(name: "Bob", emails: emails, account: box.account)
        #expect(try await store.contacts().fetch().first { $0.id == contact }?.note == "Likes coffee")
        #expect(try await store.note(aboutPerson: emails).fetch() == "")
        try await store.setNote("Eve", aboutPerson: ["eve@example.com"])
        try await store.setNote("  ", aboutPerson: ["eve@example.com"])
        #expect(try await store.note(aboutPerson: ["eve@example.com"]).fetch() == "")
        try await store.setNote("Eve", aboutPerson: ["eve@example.com"])
        try await store.removeAccount(box.account)
        #expect(try await store.note(aboutPerson: ["eve@example.com"]).fetch() == "")
    }
}

@Suite struct SubscriptionQueryTests {
    private let list = ListHeaders(listID: "letter.example", offersUnsubscribe: true, isBulk: true)

    private func bulk(_ id: String, _ list: ListHeaders, from: EmailAddress = bob, at date: Date, in mailbox: String = "inbox", read: Bool = true) -> RemoteHeader {
        var header = header(id, in: [mailbox], date: date.timeIntervalSince1970, read: read, from: from)
        header.list = list
        return header
    }

    @Test(arguments: [ContainerKind.labels, .folders]) func groupsAndCounts(kind: ContainerKind) async throws {
        let box = try await makeBox(kind), now = Date(timeIntervalSince1970: 1_750_000_000), day: TimeInterval = 86_400
        try await box.changes([
            bulk("a", list, at: now - 31 * day), bulk("b", list, from: eve, at: now - 29 * day, read: false), bulk("c", list, at: now - 40 * day, in: "archive"),
            bulk("t", list, at: now, in: "trash"),
            // No List-Id: the sender's address, and no way to unsubscribe.
            bulk("p", ListHeaders(isBulk: true), at: now - day, read: false), bulk("plain", ListHeaders(), at: now),
        ])
        let found = try await box.store.subscriptions(of: box.account, now: now).fetch()
        #expect(found.map(\.id) == ["letter.example", "bob@example.com"])
        let letter = try #require(found.first), sender = try #require(found.last)
        #expect(letter.messageCount == 3 && letter.recentCount == 1 && letter.unreadCount == 1 && letter.inboxCount == 2)
        #expect(letter.sender.email == eve.email && letter.lastDate == now - 29 * day)
        #expect(letter.latestOffering == letter.latest && letter.offer == nil && letter.unsubscribed == nil)
        #expect(sender.latestOffering == nil && sender.messageCount == 1)
        #expect(try await box.store.messages(ofList: "letter.example", account: box.account).fetch().count == 3)
        #expect(try await box.store.messages(ofList: "letter.example", account: box.account, onlyInInbox: true).fetch().count == 2)
        #expect(try await box.store.senders(ofList: "letter.example", account: box.account).fetch().map(\.email) == [bob.email, eve.email])
        #expect(try await box.store.listCoverage(of: box.account).fetch() == ListCoverage(examined: 6, total: 6))
    }

    @Test func accountsAreApart() async throws {
        let box = try await makeBox(), other = try await makeBox(store: box.store, email: "me@home.example")
        try await box.changes([bulk("a", list, at: Date())])
        try await other.changes([bulk("a", list, at: Date()), bulk("b", list, at: Date())])
        #expect(try await box.store.subscriptions(of: box.account).fetch().map(\.messageCount) == [1])
        #expect(try await box.store.messages(ofList: "letter.example", account: other.account).fetch().count == 2)
        let mine = try #require(try await box.store.localIDs([.init("a")], account: box.account).first)
        try await box.store.saveListHeaders([mine: ListHeaders()], account: other.account)
        #expect(try await box.store.subscriptions(of: box.account).fetch().count == 1)
    }

    @Test func aLaterWordChangesNothing() async throws {
        let box = try await makeBox()
        var old = header("a")
        try await box.changes([old])
        #expect(try await box.store.listCoverage(of: box.account).fetch() == ListCoverage(examined: 0, total: 1))
        #expect(try await box.store.messagesWithoutListCheck(account: box.account, downloaded: false, except: [], limit: 5).map(\.remoteID) == [.init("a")])
        old.list = list
        try await box.changes([old])
        old.list = ListHeaders()
        try await box.changes([old])
        #expect(try await box.store.subscriptions(of: box.account).fetch().map(\.id) == ["letter.example"])
        #expect(try await box.store.listCoverage(of: box.account).fetch().isComplete)
    }

    /// A database of the version before: the lists known from the bodies are there at once, the people of old mail too.
    @Test func migration() async throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "v12-unsubscribe")
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, kind, email, created_at) VALUES (1, 'test', 'me@example.com', 0);
                INSERT INTO message (id, account_id, remote_id, from_json, to_json, cc_json, subject, preview, date, discovered_at)
                    VALUES (1, 1, 'a', '[{"email":"Bob@Example.com","name":"Bob"}]', '[{"email":"me@example.com"},{"email":"bob@example.com"}]', '[]', '', '', 5, 0);
                INSERT INTO unsubscribe_offer (message_id, list_key, offer_json) VALUES (1, 'letter.example', '{}');
                """)
        }
        try Schema.migrator.migrate(queue)
        try await queue.read { (db: Database) throws -> Void in
            #expect(try String.fetchAll(db, sql: "SELECT email FROM message_person ORDER BY email") == ["bob@example.com", "me@example.com"])
            #expect(try String.fetchAll(db, sql: "SELECT list_key FROM list_message WHERE account_id = 1 AND offers = 1") == ["letter.example"])
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE list_examined = 0") == 1)
        }
    }
}
