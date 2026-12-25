import Foundation
import GRDB
import Testing
import ZestCore
@testable import ZestStore

private let kinds: [ContainerKind] = [.labels, .folders]
private let bob = EmailAddress(name: "Bob", email: "bob@example.com")

/// Every row and file of one account as text. An operation on another account must not change it.
private struct Dump: Equatable {
    var rows: [String: [String]] = [:]
    var files: [String] = []

    private static let ownedBy: [String: String] = {
        var tables = ["account": "id = ?1"]
        for table in ["mailbox", "thread", "thread_reference", "message", "retired_remote_id", "sync_state", "pending_action", "outbox",
                      "draft", "inbox_vip", "inbox_mark", "inbox_category", "inbox_sender_category", "written_to", "crm_logged", "calendar",
                      "signature", "identity", "contact", "contact_list", "unsubscribed_list", "scheduled_item",
                      "mail_policy", "sender_rule", "sender_filter", "muted_conversation", "known_sender", "policy_log",
                      "list_message", "unsubscribe_failure", "inbox_split"] { tables[table] = "account_id = ?1" }
        for table in ["calendar_event", "calendar_write", "calendar_server_state"] {
            tables[table] = "calendar_id IN (SELECT id FROM calendar WHERE account_id = ?1)"
        }
        for table in ["message_mailbox", "server_state", "body", "attachment", "invitation", "unsubscribe_offer", "message_person"] {
            tables[table] = "message_id IN (SELECT id FROM message WHERE account_id = ?1)"
        }
        tables["message_fts"] = "rowid IN (SELECT id FROM message WHERE account_id = ?1)"
        tables["mailbox_paging"] = "mailbox_id IN (SELECT id FROM mailbox WHERE account_id = ?1)"
        tables["draft_attachment"] = "draft_id IN (SELECT id FROM draft WHERE account_id = ?1)"
        return tables
    }()
    static let tables = Set(ownedBy.keys)

    init(_ box: Box) async throws {
        let account = box.account
        rows = try await box.store.read { db in
            try Self.ownedBy.mapValues { _ in [String]() }.merging(Self.ownedBy.map { table, condition in
                (table, try Row.fetchAll(db, sql: "SELECT rowid AS row, * FROM \(table) WHERE \(condition) ORDER BY rowid",
                                         arguments: [account]).map(\.description))
            }) { $1 }
        }
        let root = box.store.filesDirectory.appending(path: "\(account.rawValue)", directoryHint: .isDirectory)
        files = (FileManager.default.enumerator(atPath: root.path(percentEncoded: false))?.allObjects as? [String] ?? []).sorted()
    }

    func expectEqual(_ other: Dump, sourceLocation: SourceLocation = #_sourceLocation) {
        for table in Self.tables.sorted() { #expect(rows[table] == other.rows[table], "\(table)", sourceLocation: sourceLocation) }
        #expect(files == other.files, sourceLocation: sourceLocation)
    }
}

private struct Filled {
    var box: Box
    /// The message with a body and a mark, the unread message with a queued action, the one in Trash.
    var first: MessageID, second: MessageID, trashed: MessageID
    /// In the queue and still being written.
    var outgoing: DraftID, draft: DraftID
}

/// The same mail in every account: server ids, Message-IDs, threads, people. `word` is in the body only.
private func fill(_ box: Box, word: String) async throws -> Filled {
    let store = box.store, account = box.account
    try await box.page([
        header("2", date: 1100, subject: "Re: Zebra", read: false, rfc: "m2@x", refs: ["m1@x"], thread: "t1", from: bob),
        header("1", date: 1000, subject: "Zebra", read: false, rfc: "m1@x", thread: "t1"),
        header("3", in: ["trash"], date: 1000, subject: "Zebra trashed", rfc: "m3@x", thread: "t3"),
    ], next: "next")
    try await box.changes(removing: ["gone"])
    let ids = try await store.localIDs(["1", "2", "3"].map { .init($0) }, account: account)
    try await store.saveBody(raw: Data(word.utf8), content: BodyContent(
        html: nil, text: word, searchText: word, preview: word,
        parts: [.init(id: "1", filename: "\(word).txt", mimeType: "text/plain", contentID: nil, isInline: false, data: Data(word.utf8))],
        calendar: "BEGIN:VCALENDAR \(word)", unsubscribe: UnsubscribeOffer(web: URL(string: "https://\(word).example"), listID: "zebra.list"),
        list: ListHeaders(listID: "zebra.list", offersUnsubscribe: true, isBulk: true)),
        message: ids[0], account: account)
    try await store.enqueue(.setRead(true), messages: [ids[1]], account: account)

    var drafts: [DraftID] = []
    for subject in ["Outgoing", "Draft"] {
        let id = try await store.createDraft(DraftContent(to: [bob], subject: "\(subject) \(word)", threadID: try await box.list().first?.threadID),
                                             account: account)
        try await store.addDraftAttachment(DraftFile(filename: "a.txt", mimeType: "text/plain", content: .data(Data(word.utf8)), isEdit: true), to: id)
        drafts.append(id)
    }
    let file = try await store.outgoingFile(for: drafts[0])
    try Data(word.utf8).write(to: file.url)
    try await store.enqueueDraft(drafts[0], rfc822Path: file.path, rfcMessageID: "out@x", sendAfter: Date(timeIntervalSince1970: 0))

    try await store.setVIP("ann@example.com", true, account: account)
    try await store.setImportance(true, of: ids[0])
    try await store.setCategory(.newsletters, ofConversation: [ids[0]])
    try await store.setCategory(.notifications, ofSender: "ann@example.com", account: account)
    try await store.addSplit(InboxSplit(name: "Split \(word)", query: word), account: account)
    try await store.setUnsubscribed(.page, listOf: ids[0], account: account)
    _ = try await store.addSnoozes([ids[0]], due: Date(timeIntervalSince1970: 5000), now: Date(timeIntervalSince1970: 0), account: account)
    try await store.saveUnsubscribeFailure("No \(word)", listOf: ids[0], account: account)
    try await store.setCrmRecord("record \(word)", for: "m1@x", account: account)
    try await store.write { db in try Store.rememberWrittenTo([bob], account: account, in: db) }
    let blocked = SenderKey(rawValue: "offers@\(word).example")!
    _ = try await store.decide(.blocked, about: [blocked], cleaning: false, account: account)
    try await store.saveFilter(RemoteFilterID("f1"), for: blocked, place: .trash, account: account)
    try await store.setScreening(true, account: account)
    try await store.write { db in
        try db.execute(sql: "INSERT INTO muted_conversation (account_id, key, muted_at) VALUES (?, ?, 1)", arguments: [account, "rfc:\(word)@x"])
        try db.execute(sql: "INSERT INTO policy_log (account_id, message_key, at) VALUES (?, ?, 1)", arguments: [account, word])
    }
    try await store.addSignature(name: "Main", html: word, account: account, isDefault: true)
    try await store.applyContacts(ContactChanges(upserts: [RemoteContact(id: .init("c1"), name: word, emails: [bob.email])]), in: .saved, isFull: true, account: account)
    try await store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", isPrimary: true, canEdit: true)], account: account)
    let start = Date(timeIntervalSince1970: 1000)
    try await store.apply(CalendarChanges(upserts: [RemoteEvent(id: .init("e1"), title: word, time: .timed(start: start, end: start, timeZone: nil))],
                                          nextCursor: SyncCursor(rawValue: Data("c".utf8))),
                          to: try await store.calendarsToSync(of: account)[0].id, replacing: true)
    _ = try await store.createEvent(EventDraft(title: "New \(word)", time: .timed(start: start, end: start, timeZone: "UTC")),
                                    in: try await store.calendarsToSync(of: account)[0].id, notify: .none, account: account)
    return Filled(box: box, first: ids[0], second: ids[1], trashed: ids[2], outgoing: drafts[0], draft: drafts[1])
}

private func makePair(_ kind: ContainerKind, store: Store? = nil) async throws -> (a: Filled, b: Filled) {
    let a = try await makeBox(kind, store: store)
    let b = try await makeBox(kind, store: a.store, email: "second@example.com")
    return (try await fill(a, word: "alpha"), try await fill(b, word: "beta"))
}

@Suite struct MultiAccount {
    /// The dump the other tests rely on covers every table, and the test data gets into each of them.
    @Test func dumpCoversTheWholeSchema() async throws {
        let (a, _) = try await makePair(.folders)
        let tables = try await a.box.store.read { db in
            try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        }.filter { !$0.hasPrefix("sqlite_") && !$0.hasPrefix("grdb_") && !$0.hasPrefix("message_fts_") }
        // The notes about people belong to the user, not to an account.
        #expect(tables.subtracting(["file_garbage", "person_note"]) == Dump.tables)
        let dump = try await Dump(a.box)
        for (table, rows) in dump.rows { #expect(!rows.isEmpty, "\(table)") }
        #expect(dump.files.contains { $0.hasSuffix("alpha.txt") })
    }

    @Test(arguments: kinds) func fillingOneLeavesTheOther(_ kind: ContainerKind) async throws {
        let a = try await fill(makeBox(kind), word: "alpha")
        let before = try await Dump(a.box)
        _ = try await fill(makeBox(kind, store: a.box.store, email: "second@example.com"), word: "beta")
        try await Dump(a.box).expectEqual(before)
    }

    @Test(arguments: kinds) func listsAndThreads(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        let store = a.box.store
        for (one, other) in [(a, b), (b, a)] {
            #expect(try await one.box.list().map(\.id) == [one.second, one.first])
            #expect(try await store.mailboxes(of: one.box.account).fetch().allSatisfy { $0.accountID == one.box.account })
            let thread = try #require(try await one.box.list().first?.threadID)
            #expect(try await store.messages(inThread: thread).fetch().map(\.id) == [one.first, one.second])
            #expect(try await store.thread(thread).fetch()?.messageCount == 2)
            #expect(try await store.newestMessage(of: one.box.account).fetch() == one.trashed)
            let detail = try #require(try await store.message(one.first).fetch())
            #expect(detail.accountID == one.box.account && detail.mailboxIDs.isDisjoint(with: Set(other.box.ids.values)))
        }
        // The read mark of one copy says nothing about the other.
        try await a.box.store.enqueue(.setRead(true), messages: [a.first], account: a.box.account)
        #expect(try await a.box.item().unreadCount == 0)
        #expect(try await b.box.item().unreadCount == 1)
        #expect(try await store.unreadInInbox(of: b.box.account).fetch() == [b.first])
    }

    @Test(arguments: kinds) func search(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        let store = a.box.store
        func found(_ one: Filled, _ word: String, mailbox: MailboxID? = nil, including: [MessageID] = [], limit: Int = 100) async throws -> [MessageID] {
            try await store.searchCandidates(expression: "\"\(word)\"", in: one.box.account, mailbox: mailbox, including: including,
                                             ranked: limit, recent: limit).fetch().messages.map(\.id)
        }
        for (one, other, own, foreign) in [(a, b, "alpha", "beta"), (b, a, "beta", "alpha")] {
            #expect(try await found(one, "zebra") == [one.second, one.first])
            // The limit counts only the account's own messages.
            #expect(try await found(one, "zebra", limit: 2).count == 2)
            #expect(try await found(one, own) == [one.first])
            #expect(try await found(one, foreign).isEmpty)
            #expect(try await found(one, "zebra", mailbox: other.box["inbox"]).isEmpty)
            // Server results of the other account cannot get in either.
            #expect(try await found(one, "nothing", including: [other.first, one.first]) == [one.first])
            #expect(try await store.match("zebra", in: one.box.account).fetch().map(\.id).allSatisfy { [one.first, one.second, one.trashed].contains($0) })
            #expect(try await store.match(foreign, in: one.box.account).fetch().isEmpty)
        }
        #expect(try await store.applyFound([header("old", date: 1, subject: "Ancient")], ids: [.init("old"), .init("1")],
                                           account: a.box.account).contains(a.first))
        #expect(try await store.unknown([.init("old")], account: b.box.account) == [.init("old")])
        #expect(try await found(b, "ancient").isEmpty)
    }

    @Test(arguments: kinds) func people(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        let store = a.box.store
        try await a.box.changes([header("secret", from: .init(email: "secret@example.com"))])
        // The first mailbox writes from a second address, and to someone the other one does not know.
        let work = a.box["work"]
        try await store.write { db in try db.execute(sql: "UPDATE mailbox SET role = 'sent' WHERE id = ?", arguments: [work]) }
        var sent = header("sent", in: ["work"], from: .init(email: "alias@example.com")); sent.to = [.init(email: "carl@example.com")]
        try await a.box.changes([sent])

        let first = try await store.correspondents(of: a.box.account).fetch(), second = try await store.correspondents(of: b.box.account).fetch()
        #expect(Set(first.map(\.address.email)).isSuperset(of: ["secret@example.com", "carl@example.com", "alias@example.com"]))
        #expect(Set(second.map(\.address.email)) == ["ann@example.com", "bob@example.com", "me@example.com"])
        #expect(second.first { $0.address.email == "bob@example.com" }?.received == 1)
        #expect(try await store.ownAddresses(of: a.box.account) == ["me@example.com", "alias@example.com"])
        #expect(try await store.ownAddresses(of: b.box.account) == ["second@example.com"])
        #expect(try await store.inboxState(of: a.box.account).fetch().writtenTo == ["bob@example.com", "carl@example.com"])
        #expect(try await store.inboxState(of: b.box.account).fetch().writtenTo == ["bob@example.com"])
    }

    @Test(arguments: kinds) func smartInbox(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        let store = a.box.store
        try await store.setInboxMode(.newest, account: a.box.account)
        try await store.setVIP("ann@example.com", false, account: a.box.account)
        try await store.setImportance(false, of: a.first)
        try await store.setCategory(.people, ofConversation: [a.first])
        try await store.setCategory(nil, ofSender: "ann@example.com", account: a.box.account)
        // Without a Message-ID a mark is kept by the server id, and those coincide too.
        var plain = header("plain"); plain.rfcMessageID = nil
        try await a.box.changes([plain]); try await b.box.changes([plain])
        let ids = try await store.localIDs([.init("plain")], account: a.box.account)
        try await store.setImportance(true, of: ids[0])

        let first = try await store.inboxState(of: a.box.account).fetch(), second = try await store.inboxState(of: b.box.account).fetch()
        #expect(first.mode == .newest && first.vips.isEmpty && first.marks == [a.first: false, ids[0]: true])
        #expect(second.mode == .smart && second.vips == ["ann@example.com"] && second.marks == [b.first: true])
        #expect(first.categories == [a.first: .people] && first.senderCategories.isEmpty)
        #expect(second.categories == [b.first: .newsletters] && second.senderCategories == ["ann@example.com": .notifications])
        #expect(try await store.crmRecord(for: "m1@x", account: a.box.account) == "record alpha")
        #expect(try await store.crmRecord(for: "m1@x", account: b.box.account) == "record beta")
    }

    @Test(arguments: kinds) func bodiesAndAttachments(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        for (one, word) in [(a, "alpha"), (b, "beta")] {
            let body = try #require(try await one.box.store.message(one.first).fetch()?.body)
            #expect(body.text == word && body.attachments.map(\.filename) == ["\(word).txt"])
            #expect(try Data(contentsOf: body.rawURL) == Data(word.utf8))
            #expect(try Data(contentsOf: body.attachments[0].fileURL) == Data(word.utf8))
        }
    }

    @Test(arguments: kinds) func queues(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        let store = a.box.store
        for (one, word) in [(a, "alpha"), (b, "beta")] {
            let account = one.box.account
            #expect(try await store.pendingActions(of: account).fetch().map(\.messageID) == [one.second])
            #expect(Set(try await store.drafts(of: account).fetch().map(\.id)) == [one.outgoing, one.draft])
            let taken = try #require(try await store.takeActions(account: account, limit: 100))
            #expect(taken.items.map(\.messageID) == [one.second])
            #expect(try await store.takeActions(account: account, limit: 100) == nil)
            guard case let .send(item) = try await store.takeDraftWork(account: account, verifyDelay: .zero) else {
                Issue.record("nothing to send"); return
            }
            #expect(item.draftID == one.outgoing)
            #expect(try Data(contentsOf: item.rfc822URL) == Data(word.utf8))
        }
        // A launch of one engine must not take over what the other one is sending.
        let before = try await Dump(b.box)
        try await store.prepare(a.box.account, capabilities: kind == .labels ? labelCapabilities : folderCapabilities)
        try await store.closeAllDrafts(account: a.box.account)
        try await store.sendOutgoingNow(account: a.box.account)
        try await Dump(b.box).expectEqual(before)
        #expect(try await store.hasUnsentActions(account: b.box.account))
        #expect(try await store.nextDraftWorkDate(account: b.box.account, verifyDelay: .zero) == nil)
        #expect(try await store.nextDraftWorkDate(account: a.box.account, verifyDelay: .zero) != nil)
    }

    /// An action names a message by its local id: a foreign one must not go to this account's server.
    @Test(arguments: kinds) func foreignMessagesAreNotTouched(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        let before = try await Dump(b.box)
        #expect(try await a.box.store.enqueue(.trash, messages: [b.first, b.second], account: a.box.account) == false)
        try await Dump(b.box).expectEqual(before)
        #expect(try await a.box.store.pendingActions(of: a.box.account).fetch().map(\.messageID) == [a.second])
    }

    /// The thread of a draft is translated into the server's id only within the account.
    @Test func foreignThreadIsNotSent() async throws {
        let (a, b) = try await makePair(.labels)
        let store = a.box.store
        let thread = try #require(try await b.box.list().first?.threadID)
        try await store.completeOutgoing(a.outgoing)
        let id = try await store.createDraft(DraftContent(to: [bob], threadID: thread), account: a.box.account)
        let file = try await store.outgoingFile(for: id)
        try await store.enqueueDraft(id, rfc822Path: file.path, rfcMessageID: "foreign@x", sendAfter: Date(timeIntervalSince1970: 0))
        guard case let .send(item) = try await store.takeDraftWork(account: a.box.account, verifyDelay: .zero) else {
            Issue.record("nothing to send"); return
        }
        #expect(item.draftID == id && item.thread == nil)
        guard case let .send(own) = try await store.takeDraftWork(account: b.box.account, verifyDelay: .zero) else {
            Issue.record("nothing to send"); return
        }
        #expect(own.thread == .init("t1"))
    }

    @Test(arguments: kinds) func newMail(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        let store = a.box.store
        try await store.apply(ChangeBatch(upserts: [header("new", date: 5000, read: false)], nextCursor: .init(rawValue: Data("d".utf8))),
                              scope: .account, account: a.box.account)
        let new = try await store.localIDs([.init("new")], account: a.box.account)
        #expect(try await store.newMail(among: new + [b.first], since: Date(timeIntervalSince1970: 1000), account: a.box.account) == new)
        #expect(try await store.newMail(among: new, since: Date(timeIntervalSince1970: 1000), account: b.box.account).isEmpty)
        #expect(try await store.unreadInInbox(of: b.box.account).fetch() == [b.first])
    }

    /// Everything the engine does to one account, including the destructive parts.
    @Test(arguments: kinds) func destructiveWorkStaysInside(_ kind: ContainerKind) async throws {
        let (a, b) = try await makePair(kind)
        let store = a.box.store, account = a.box.account, before = try await Dump(b.box)
        let future = Date().addingTimeInterval(3600)

        if let taken = try await store.takeActions(account: account, limit: 100) {
            try await store.confirm(taken, account: account)
            try await store.settle(taken.items.map(\.id), account: account)
        }
        try await store.enqueue(.archive, messages: [a.first], account: account)
        if let taken = try await store.takeActions(account: account, limit: 100) {
            try await store.fail(taken.items, failure: .init(code: .rejected, message: "no"), account: account)
        }
        try await store.completeOutgoing(a.outgoing)
        try await store.finishDraft(a.draft)
        try await a.box.changes([header("1", in: ["work"], date: 1000, rfc: "m1@x", thread: "t9")], removing: ["2"])
        try await store.enqueue(.setFlagged(true), messages: [a.first], account: account)
        for scope in [StoredScope.mailbox(a.box["inbox"]), .account] {
            try await store.rebuild(scope, from: [MailboxSnapshot(mailbox: a.box["inbox"], headers: [], nextToken: nil)],
                                    cursor: .init(rawValue: Data("r".utf8)), started: future, account: account)
        }
        try await store.separateTwins(in: a.box["inbox"], before: future)
        try await store.replaceMailboxes([RemoteMailbox(id: .init("inbox"), name: "Renamed", kind: kind, role: .inbox)], account: account,
                                         updateCounts: true)
        try await store.purgeLost(before: future, account: account)
        #expect(try await a.box.list().isEmpty)
        try await Dump(b.box).expectEqual(before)

        try await store.reindexFullText()
        try await Dump(b.box).expectEqual(before)
    }

    @Test(arguments: kinds) func removalErasesExactlyOne(_ kind: ContainerKind) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (a, b) = try await makePair(kind, store: try Store.open(directory: directory))
        let store = a.box.store, before = try await Dump(b.box)
        let files = store.filesDirectory.appending(path: "\(a.box.account.rawValue)", directoryHint: .isDirectory)
        // The app crashed after writing a body's files but before the transaction: no row mentions them.
        let stray = files.appending(path: "99-stray", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)

        try await store.removeAccount(a.box.account)

        try await Dump(b.box).expectEqual(before)
        #expect(!exists(files))
        let gone = try await Dump(a.box)
        for (table, rows) in gone.rows { #expect(rows.isEmpty, "\(table)") }
        // Nothing is left without an owner either.
        let counts = try await store.read { db in
            try Dictionary(uniqueKeysWithValues: Dump.tables.union(["file_garbage"]).map {
                ($0, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? 0)
            })
        }
        #expect(counts == before.rows.mapValues(\.count).merging(["file_garbage": 0]) { $1 })
        let violations = try await store.read { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count }
        #expect(violations == 0)
        try await store.write { db in try db.execute(sql: "INSERT INTO message_fts(message_fts) VALUES('integrity-check')") }
        #expect(try await store.match("beta", in: b.box.account).fetch().map(\.id) == [b.first])
        #expect(try await store.match("alpha", in: b.box.account).fetch().isEmpty)

        // The same mailbox connected again starts empty, comes last and does not get the old identifiers.
        let again = try await store.openAccount(kind: "test", email: "me@example.com")
        #expect(again.rawValue > b.box.account.rawValue)
        #expect(try await store.accounts().fetch().map(\.id) == [b.box.account, again])
        #expect(try await store.inboxState(of: again).fetch() == InboxState(savedContacts: [bob.email]))  // The contact of the other account.
    }

    // MARK: - The list of accounts

    @Test func accountsKeepTheOrderTheyWereAddedIn() async throws {
        let store = try Store.inMemory()
        var ids: [AccountID] = []
        for (kind, email) in [("z", "z@example.com"), ("a", "m@example.com"), ("m", "a@example.com"), ("a", "z@example.com")] {
            ids.append(try await store.openAccount(kind: kind, email: email))
        }
        // Opening a known account again changes neither its id nor its place.
        #expect(try await store.openAccount(kind: "z", email: "z@example.com", displayName: "Z") == ids[0])
        #expect(try await store.accounts().fetch().map(\.id) == ids)

        var values = store.accounts().values.makeAsyncIterator()
        #expect(try await values.next()?.count == 4)
        try await store.removeAccount(ids[1])
        #expect(try await values.next()?.map(\.id) == [ids[0], ids[2], ids[3]])
    }

    @Test(arguments: [true, false]) func unreadCountsPerAccount(_ serverCounts: Bool) async throws {
        let a = try await makeBox(counts: serverCounts)
        let b = try await makeBox(store: a.store, email: "second@example.com")
        let empty = try await a.store.openAccount(kind: "test", email: "empty@example.com")
        let query = a.store.inboxUnreadCounts(), base = serverCounts ? 10 : 0
        try await b.page([header("1", read: false), header("2", read: false), header("3", in: ["work"], read: false)])
        var values = query.values.makeAsyncIterator()
        #expect(try await values.next() == [a.account: base, b.account: 2, empty: 0])
        // An action that has not reached the server counts already.
        let id = try await b.store.localIDs([.init("1")], account: b.account)
        try await b.store.enqueue(.setRead(true), messages: id, account: b.account)
        #expect(try await values.next() == [a.account: base, b.account: 1, empty: 0])
        #expect(try await a.item().unreadCount == base)
        #expect(try await b.item().unreadCount == 1)
        try await a.store.removeAccount(b.account)
        #expect(try await values.next() == [a.account: base, empty: 0])
    }
}
