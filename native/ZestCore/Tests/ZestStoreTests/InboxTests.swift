import Foundation
import GRDB
import Testing
import ZestCore
@testable import ZestStore

private func draft(_ to: [String], cc: [String] = []) -> DraftContent {
    DraftContent(to: to.map { .init(email: $0) }, cc: cc.map { .init(email: $0) }, subject: "s")
}

@Suite struct InboxStateTests {
    @Test func modeAndVIPs() async throws {
        let box = try await makeBox()
        #expect(try await box.store.inboxState(of: box.account).fetch() == InboxState())
        try await box.store.setInboxMode(.newest, account: box.account)
        try await box.store.setVIP(" Ann@Example.com", true, account: box.account)
        try await box.store.setVIP("ann@example.com", true, account: box.account)
        try await box.store.setVIP("bob@example.com", true, account: box.account)
        try await box.store.setVIP("  ", true, account: box.account)
        var state = try await box.store.inboxState(of: box.account).fetch()
        #expect(state.mode == .newest && state.vips == ["ann@example.com", "bob@example.com"])
        try await box.store.setVIP("ANN@example.com", false, account: box.account)
        state = try await box.store.inboxState(of: box.account).fetch()
        #expect(state.vips == ["bob@example.com"])
        let other = try await box.store.openAccount(kind: "test", email: "other@example.com")
        #expect(try await box.store.inboxState(of: other).fetch() == InboxState())
    }

    /// The user's decision survives both deletion of the message row and a move with a new id.
    @Test(arguments: [ContainerKind.labels, .folders])
    func marksSurviveRebuild(_ kind: ContainerKind) async throws {
        let box = try await makeBox(kind)
        try await box.page([header("a"), header("b")])
        let id = try #require(try await box.list().first { $0.id.rawValue == 1 }).id
        try await box.store.setImportance(false, of: id)
        #expect(try await box.store.inboxState(of: box.account).fetch().marks == [id: false])
        try await box.store.write { db in try db.execute(sql: "DELETE FROM message") }
        #expect(try await box.store.inboxState(of: box.account).fetch().marks.isEmpty)
        try await box.page([header("moved", rfc: "a@x")])
        let again = try #require(try await box.list().first).id
        #expect(try await box.store.inboxState(of: box.account).fetch().marks == [again: false])
        try await box.store.setImportance(nil, of: again)
        #expect(try await box.store.inboxState(of: box.account).fetch().marks.isEmpty)
    }

    @Test func markWithoutMessageID() async throws {
        let box = try await makeBox()
        var plain = header("plain"); plain.rfcMessageID = nil
        try await box.page([plain, header("x", rfc: "remote:plain")])
        let id = try #require(try await box.store.localIDs([.init("plain")], account: box.account).first)
        try await box.store.setImportance(true, of: id)
        #expect(try await box.store.inboxState(of: box.account).fetch().marks[id] == true)
        await #expect(throws: StoreError.messageNotFound) { try await box.store.setImportance(true, of: MessageID(rawValue: 999)) }
    }

    /// Like importance, and the last decision about a conversation replaces the earlier ones.
    @Test(arguments: [ContainerKind.labels, .folders])
    func categoriesSurviveRebuild(_ kind: ContainerKind) async throws {
        let box = try await makeBox(kind), store = box.store
        func categories() async throws -> [MessageID: InboxCategory] { try await store.inboxState(of: box.account).fetch().categories }
        var plain = header("plain"); plain.rfcMessageID = nil
        try await box.page([header("a", date: 1), header("b", date: 2), plain])
        func id(_ remote: String) async throws -> MessageID { try #require(try await store.localIDs([.init(remote)], account: box.account).first) }
        let (a, b, c) = try await (id("a"), id("b"), id("plain"))
        try await store.setCategory(.newsletters, ofConversation: [a])
        try await store.setCategory(.people, ofConversation: [c])
        #expect(try await categories() == [a: .newsletters, c: .people])
        try await store.setCategory(.notifications, ofConversation: [b, a])
        #expect(try await categories() == [b: .notifications, c: .people])
        #expect(try await store.inboxState(of: box.account).fetch().marks.isEmpty, "importance is something else")
        try await store.write { db in try db.execute(sql: "DELETE FROM message") }
        #expect(try await categories().isEmpty)
        try await box.page([header("moved", rfc: "b@x")])
        let again = try await id("moved")
        #expect(try await categories() == [again: .notifications])
        try await store.setCategory(nil, ofConversation: [again])
        #expect(try await categories().isEmpty)
        await #expect(throws: StoreError.messageNotFound) { try await store.setCategory(.people, ofConversation: [MessageID(rawValue: 999)]) }
    }

    @Test func categoriesOfSenders() async throws {
        let box = try await makeBox()
        func senders() async throws -> [String: InboxCategory] { try await box.store.inboxState(of: box.account).fetch().senderCategories }
        async let seen = firstValue(box.store.inboxState(of: box.account)) { !$0.senderCategories.isEmpty }
        try await box.store.setCategory(.newsletters, ofSender: " Shop@Example.com", account: box.account)
        try await box.store.setCategory(.people, ofSender: "  ", account: box.account)
        #expect(try await seen.senderCategories == ["shop@example.com": .newsletters])
        try await box.store.setCategory(.notifications, ofSender: "shop@example.com", account: box.account)
        #expect(try await senders() == ["shop@example.com": .notifications])
        try await box.store.setCategory(nil, ofSender: "SHOP@example.com", account: box.account)
        #expect(try await senders().isEmpty)
        let other = try await box.store.openAccount(kind: "test", email: "other@example.com")
        try await box.store.setCategory(.people, ofSender: "shop@example.com", account: other)
        #expect(try await senders().isEmpty)
    }

    /// A row of the list knows of a newsletter exactly when the search does, also when it is found out later.
    @Test func rowsKnowNewsletters() async throws {
        let box = try await makeBox()
        var letter = header("letter"), plain = header("plain")
        letter.list = ListHeaders(listID: "a.example", isBulk: true)
        plain.list = ListHeaders()
        try await box.page([letter, plain, header("later")])
        func bulk() async throws -> Set<MessageID> { Set(try await box.list().filter(\.isBulk).map(\.id)) }
        func found() async throws -> Set<MessageID> {
            let limits = SearchLimits(conditions: [SearchCondition(.local(.mailingList))])
            return Set(try await box.store.searchCandidates(expression: nil, in: box.account, limits: limits).fetch().messages.map(\.row).filter(\.isBulk).map(\.id))
        }
        let first = try await bulk()
        #expect(first == Set(try await box.store.localIDs([.init("letter")], account: box.account)))
        #expect(try await found() == first)
        let later = try #require(try await box.store.localIDs([.init("later")], account: box.account).first)
        async let changed = firstValue(box.store.messages(in: box["inbox"], limit: 10)) { $0.contains { $0.id == later && $0.isBulk } }
        try await box.store.saveListHeaders([later: ListHeaders(offersUnsubscribe: true, isBulk: true)], account: box.account)
        #expect(try await changed.count == 3)
        let known = try await bulk()
        #expect(known.count == 2)
        #expect(try await found() == known)
    }

    /// What the user decided in the previous version stays.
    @Test func categoriesLeaveOldDecisionsAlone() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "v16-splits")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, kind, email, created_at, inbox_mode) VALUES (1, 'test', 'me@example.com', 0, 'newest');
                INSERT INTO inbox_vip (account_id, email) VALUES (1, 'ann@example.com');
                INSERT INTO inbox_mark (account_id, message_key, is_important) VALUES (1, 'a@x', 1), (1, 'remote:7', 0);
                """)
        }
        try Schema.migrator.migrate(queue)
        #expect(try queue.read { try String.fetchOne($0, sql: "SELECT inbox_mode FROM account") } == "newest")
        #expect(try queue.read { try String.fetchAll($0, sql: "SELECT email FROM inbox_vip") } == ["ann@example.com"])
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM inbox_mark") } == 2)
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM inbox_category") } == 0)
    }

    @Test func remembersWhomWeWroteTo() async throws {
        let box = try await makeBox()
        let me = EmailAddress(email: "ME@example.com")
        var own = header("own", in: ["archive"], from: me); own.to = [.init(email: "Bob@Example.com")]; own.cc = [.init(email: "cc@example.com")]
        var unsent = header("draft", in: ["archive"], from: me); unsent.to = [.init(email: "later@example.com")]; unsent.isDraft = true
        var foreign = header("in"); foreign.to = [.init(email: "stranger@example.com")]
        try await box.changes([own, unsent, foreign])
        #expect(try await box.store.inboxState(of: box.account).fetch().writtenTo == ["bob@example.com"])
        // A message sent from here counts at once, not when it appears in Sent.
        let id = try await box.store.createDraft(draft(["New@Example.com"], cc: ["copy@example.com"]), account: box.account)
        try await box.store.completeOutgoing(id)
        #expect(try await box.store.inboxState(of: box.account).fetch().writtenTo == ["bob@example.com", "new@example.com"])
    }

    /// The user's second address is learned from Sent, and mail from it counts as outgoing.
    @Test func aliasesComeFromSentMail() async throws {
        let box = try await makeBox()
        try await box.store.write { db in try db.execute(sql: "UPDATE mailbox SET role = 'sent' WHERE remote_id = 'work'") }
        var own = header("own", in: ["work"], from: .init(email: "Alias@Example.com")); own.to = [.init(email: "bob@example.com")]
        try await box.changes([own, header("main", in: ["work"], from: .init(email: "me@example.com")), header("in")])
        #expect(try await box.store.inboxState(of: box.account).fetch().aliases == ["alias@example.com"])
        let people = try await box.store.correspondents(of: box.account).fetch()
        #expect(people.first { $0.address.email == "bob@example.com" }?.sent == 1)
        #expect(people.first { $0.address.email == "Alias@Example.com" }?.received == 0)
    }

    @Test func observationIgnoresFlags() async throws {
        let box = try await makeBox()
        try await box.page([header("a")])
        async let changed = firstValue(box.store.inboxState(of: box.account)) { !$0.vips.isEmpty }
        try await box.store.setVIP("ann@example.com", true, account: box.account)
        #expect(try await changed.vips == ["ann@example.com"])
    }

    /// A database of the previous version: the people written to and the list boundary are restored from the
    /// messages.
    @Test func migrationFromPreviousVersion() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "v2-drafts")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, kind, email, created_at) VALUES (1, 'test', 'Me@example.com', 0);
                INSERT INTO mailbox (id, account_id, remote_id, kind, role, name) VALUES (1, 1, 'i', 'labels', 'inbox', 'I'), (2, 1, 's', 'labels', 'sent', 'S');
                INSERT INTO mailbox_paging (mailbox_id, first_page_loaded, next_token) VALUES (1, 1, 't');
                INSERT INTO message (id, account_id, from_json, to_json, date, discovered_at, is_draft) VALUES
                    (1, 1, '[{"email":"me@Example.com"}]', '[{"email":"Ann@example.com"},{"email":" "}]', 50, 0, 0),
                    (2, 1, '[{"email":"alias@example.com"}]', '[{"email":"bob@example.com"}]', 40, 0, 0),
                    (3, 1, '[{"email":"x@example.com"}]', '[{"email":"no@example.com"}]', 30, 0, 0),
                    (4, 1, '[{"email":"me@example.com"}]', '[{"email":"draft@example.com"}]', 30, 0, 1);
                INSERT INTO message_mailbox (message_id, mailbox_id, date) VALUES (1, 1, 50), (3, 1, 30), (2, 2, 40);
                """)
        }
        try Schema.migrator.migrate(queue)
        let (written, bound, mode) = try queue.read { db in
            (try String.fetchSet(db, sql: "SELECT email FROM written_to"),
             try Int64.fetchOne(db, sql: "SELECT loaded_until FROM mailbox_paging"),
             try String.fetchOne(db, sql: "SELECT inbox_mode FROM account"))
        }
        #expect(written == ["ann@example.com", "bob@example.com"])
        #expect(bound == 30 && mode == "smart")
    }
}

@Suite struct CorrespondentTests {
    @Test func summarizesCorrespondence() async throws {
        let box = try await makeBox()
        let me = EmailAddress(email: "me@example.com")
        var own = header("own", in: ["archive"], date: 500, from: me)
        own.to = [.init(email: "ANN@example.com"), .init(name: "Carl", email: "carl@example.com")]
        own.cc = [.init(name: "Copy", email: "copy@example.com")]
        try await box.changes([
            header("old", date: 100, from: .init(name: "Ann Old", email: "ann@example.com")),
            header("new", date: 300, from: .init(name: "Ann New", email: "ann@example.com")), own,
            header("spam", in: ["trash"], from: .init(email: "spam@example.com")),
        ])
        let people = try await box.store.correspondents(of: box.account).fetch()
        func person(_ key: String) -> Correspondent? { people.first { $0.address.email.lowercased() == key } }
        let ann = try #require(person("ann@example.com"))
        #expect(ann.address.name == "Ann New" && ann.received == 2 && ann.sent == 1)
        #expect(ann.lastSent == Date(timeIntervalSince1970: 500) && ann.lastSeen == ann.lastSent)
        #expect(person("carl@example.com")?.sent == 1 && person("carl@example.com")?.received == 0)
        #expect(person("copy@example.com")?.sent == 0 && person("copy@example.com")?.lastSeen == nil)
        #expect(person("spam@example.com") == nil)
        #expect(people.count == 4) // and the owner too
    }
}

@Suite struct ListFrontierTests {
    /// An old message found by search does not enter the list leaving a gap, but appears when scrolling reaches
    /// it.
    @Test func foundMailWaitsForScrolling() async throws {
        let box = try await makeBox()
        try await box.page([header("c", date: 300), header("b", date: 200)], next: "2")
        let found = try await box.store.applyFound([header("old", date: 50, subject: "Contract")],
                                                   ids: [.init("old"), .init("gone"), .init("c")], account: box.account)
        #expect(found.count == 2)
        #expect(try await box.list().map(\.date.timeIntervalSince1970) == [300, 200])
        #expect(try await box.store.messageIDs(in: box["inbox"]).fetch().count == 2)
        #expect(try await box.store.loadedMailboxes(of: box.account).first?.messageCount == 2)
        #expect(try await box.store.searchCandidates(expression: "\"contract\"", in: box.account).fetch().messages.count == 1)

        // New mail at the top is visible at once.
        try await box.changes([header("d", date: 400)])
        #expect(try await box.list().count == 3)
        // A page of only known messages still advances the list.
        let added = try await box.store.apply(HeaderPage(headers: [header("old", date: 50, subject: "Contract")], nextToken: .init("3")),
                                              mailbox: box["inbox"], requested: .init("2"), account: box.account)
        #expect(added == 1)
        #expect(try await box.list().map(\.date.timeIntervalSince1970) == [400, 300, 200, 50])
    }

    @Test func endOfListShowsEverything() async throws {
        let box = try await makeBox()
        try await box.page([header("b", date: 200)], next: nil)
        try await box.changes([header("ancient", date: 1)])
        #expect(try await box.list().count == 2)
    }

    /// The token has expired: page from the beginning, but what is shown is not hidden.
    @Test func restartKeepsLoadedPart() async throws {
        let box = try await makeBox()
        try await box.page([header("c", date: 300)], next: "2")
        try await box.store.apply(HeaderPage(headers: [header("b", date: 200)], nextToken: .init("3")), mailbox: box["inbox"],
                                  requested: .init("2"), account: box.account)
        try await box.store.restartPaging(of: box["inbox"])
        #expect(try await box.list().count == 2)
        #expect(try await box.page([header("c", date: 300)], next: "2") == 0)
        #expect(try await box.list().count == 2)
    }

    @Test func unknownIDs() async throws {
        let box = try await makeBox()
        try await box.page([header("a")])
        #expect(try await box.store.unknown([.init("a"), .init("b")], account: box.account) == [.init("b")])
    }
}
