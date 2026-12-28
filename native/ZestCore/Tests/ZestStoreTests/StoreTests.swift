import Foundation
import GRDB
import Synchronization
import Testing
import ZestCore
@testable import ZestStore

@Suite struct StoreBasics {
    @Test func migratesFromEmptyAndReopens() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let box = try await makeBox(store: try Store.open(directory: directory))
            try await box.page([header("a")])
            let mode = try await box.store.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }
            #expect(mode == "wal")
        }
        let store = try Store.open(directory: directory)
        let account = try #require(try await store.accounts().fetch().first)
        let inbox = try #require(try await store.mailbox(of: account.id, role: .inbox).fetch())
        #expect(try store.messages(in: inbox.id, limit: 10).fetchNow().map(\.subject) == ["Subject"])
        let tables = try await store.read { db in try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
        #expect(tables.isSuperset(of: ["account", "mailbox", "message", "message_mailbox", "thread", "body", "attachment",
                                       "sync_state", "pending_action", "outbox", "message_fts"]))
        try await store.read { db in try db.checkForeignKeys() }
    }

    /// A database of the previous app version opens with all messages and can be written to.
    @Test func upgradesFromFirstVersion() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let old = try DatabaseQueue(path: directory.appending(path: "mail.sqlite").path(percentEncoded: false))
            try Schema.migrator.migrate(old, upTo: "v1")
            try await old.write { db in
                try db.execute(sql: "INSERT INTO account (kind, email, created_at) VALUES ('test', 'me@example.com', 0)")
                try db.execute(sql: "INSERT INTO mailbox (account_id, remote_id, name, kind, role, position) VALUES (1, 'inbox', 'Inbox', 'labels', 'inbox', 0)")
            }
        }
        let store = try Store.open(directory: directory)
        let account = try #require(try await store.accounts().fetch().first)
        #expect(account.email == "me@example.com")
        #expect(try await store.mailbox(of: account.id, role: .inbox).fetch() != nil)
        let id = try await store.createDraft(DraftContent(subject: "Hi"), account: account.id)
        try await store.addDraftAttachment(DraftFile(filename: "a/b.txt", mimeType: "text/plain", content: .data(Data("x".utf8)),
                                                     isEdit: true), to: id)
        let file = try #require(try await store.draft(id).fetch()?.attachments.first)
        #expect(file.filename == "a/b.txt" && FileManager.default.fileExists(atPath: file.fileURL.path(percentEncoded: false)))
        try await store.finishDraft(id)
        _ = try Store.open(directory: directory) // leftovers are removed no later than the next opening
        #expect(!FileManager.default.fileExists(atPath: file.fileURL.path(percentEncoded: false)))
        try await store.read { db in try db.checkForeignKeys() }
    }

    @Test func roundTripsHeader() async throws {
        let box = try await makeBox()
        var original = header("a", in: ["inbox", "work"], date: 1234.567, subject: "Привет 👋", read: false, rfc: "x@y",
                              refs: ["p@y", "q@y"], thread: "T")
        original.cc = [.init(name: "Cc", email: "cc@example.com")]
        original.isFlagged = true; original.isAnswered = true; original.isDraft = true
        original.hasAttachments = true; original.size = 42
        try await box.page([original])
        let row = try #require(try await box.list().first)
        let detail = try #require(try await box.store.message(row.id).fetch())
        #expect(detail.row == row)
        #expect(row.from == original.from && row.to == original.to && detail.cc == original.cc)
        #expect(row.subject == original.subject && row.preview == original.preview)
        #expect(abs(row.date.timeIntervalSince(original.date)) < 0.002)
        #expect(!row.isRead && row.isFlagged && row.isAnswered && row.isDraft && row.hasAttachments)
        #expect(detail.size == 42 && detail.rfcMessageID == "x@y" && detail.inReplyTo == "q@y" && detail.references == ["p@y", "q@y"])
        #expect(detail.mailboxIDs == [box["inbox"], box["work"]])
        #expect(detail.bodyState == .none && detail.body == nil)
    }

    @Test func mailboxTreeAndRemoval() async throws {
        let box = try await makeBox()
        #expect(try await box.item("work").parentID == box["inbox"])
        try await box.page([header("a", in: ["inbox", "work"])])
        try await box.store.replaceMailboxes([RemoteMailbox(id: .init("inbox"), name: "Renamed", kind: .labels, role: .inbox)],
                                             account: box.account, updateCounts: true)
        #expect(try await box.store.mailboxes(of: box.account).fetch().map(\.name) == ["Renamed"])
        let row = try #require(try await box.list().first)
        #expect(try await box.store.message(row.id).fetch()?.mailboxIDs == [box["inbox"]])
    }

    @Test func paginationWithEqualDates() async throws {
        let box = try await makeBox()
        // Seven messages share each date: a page boundary always falls inside a group.
        try await box.page((0..<100).map { header("m\($0)", date: Double($0 / 7)) })
        let all = try await box.list()
        #expect(all.count == 100)
        #expect(all.map(\.date) == all.map(\.date).sorted(by: >))
        var paged: [MessageRow] = []
        while true {
            let next = try await box.store.messages(in: box["inbox"], limit: 9, after: paged.last?.cursor).fetch()
            if next.isEmpty { break }
            paged += next
        }
        #expect(paged == all)
        #expect(try await box.store.messageIDs(in: box["inbox"]).fetch() == all.map(\.id))
        let some = [all[50].id, all[3].id, MessageID(rawValue: 99_999)]
        #expect(try await box.store.rows(some).fetch() == [all[50], all[3]])
    }

    @Test func countsFollowServerOrLocal() async throws {
        let local = try await makeBox()
        try await local.page([header("a", read: false), header("b")])
        #expect(try await local.item().unreadCount == 1)
        #expect(try await local.item().totalCount == 2)

        // The server knows about messages the database does not have: its number matters more, and actions
        // change it at once.
        let remote = try await makeBox(counts: true)
        try await remote.page([header("a", read: false), header("b")])
        #expect(try await remote.item().unreadCount == 10)
        let a = try #require(try await remote.list().first { !$0.isRead })
        try await remote.store.enqueue(.setRead(true), messages: [a.id], account: remote.account)
        #expect(try await remote.item().unreadCount == 9)
        try await remote.store.enqueue(.archive, messages: [a.id], account: remote.account)
        #expect(try await remote.item().totalCount == 19)
        #expect(try await remote.item().unreadCount == 9)
        while let outgoing = try await remote.store.takeActions(account: remote.account, limit: 10) {
            try await remote.store.confirm(outgoing, account: remote.account)
        }
        #expect(try await remote.item().unreadCount == 9)
        #expect(try await remote.item().totalCount == 19)
        let confirmed = try await remote.store.confirmedActions(of: remote.account)
        try await remote.store.settle(confirmed.map(\.id), account: remote.account)
        #expect(try await remote.item().unreadCount == 9)
        #expect(try await remote.item().totalCount == 19)
    }
}

@Suite struct BodiesAndSearch {
    static func content(_ text: String, parts: [BodyContent.Part] = []) -> BodyContent {
        BodyContent(html: "<p>\(text)</p>", text: text, searchText: text, preview: String(text.prefix(20)), parts: parts)
    }

    @Test func bodyFilesLiveAndDieWithMessage() async throws {
        let box = try await makeBox()
        try await box.page([header("a", preview: ""), header("b")])
        let ids = Dictionary(uniqueKeysWithValues: try await box.list().map { ($0.preview, $0.id) })
        let a = try #require(ids[""]), b = try #require(ids["Preview"])
        let parts = [BodyContent.Part(id: "2", filename: "../../evil/Отчёт.pdf", mimeType: "application/pdf", contentID: nil,
                                      isInline: false, data: Data("pdf".utf8)),
                     BodyContent.Part(id: "3", filename: "", mimeType: "image/png", contentID: "cid1", isInline: true,
                                      data: Data("png".utf8))]
        try await box.store.saveBody(raw: Data("raw".utf8), content: Self.content("one", parts: parts), message: a, account: box.account)
        try await box.store.saveBody(raw: Data("raw b".utf8), content: Self.content("two"), message: b, account: box.account)
        let first = try #require(try await box.store.message(a).fetch())
        let body = try #require(first.body)
        #expect(first.bodyState == .loaded && first.row.hasAttachments && first.row.preview == "one")
        #expect(try Data(contentsOf: body.rawURL) == Data("raw".utf8))
        #expect(body.attachments.map(\.filename) == ["../../evil/Отчёт.pdf", ""])
        #expect(body.attachments.map(\.isInline) == [false, true])
        for attachment in body.attachments {
            #expect(attachment.fileURL.standardizedFileURL.path().hasPrefix(box.store.filesDirectory.standardizedFileURL.path()))
            #expect(try Data(contentsOf: attachment.fileURL).count == 3)
        }

        // Saving again leaves no old files behind.
        try await box.store.saveBody(raw: Data("raw2".utf8), content: Self.content("one"), message: a, account: box.account)
        #expect(!exists(body.rawURL))
        let second = try #require(try await box.store.message(a).fetch()?.body)
        #expect(second.attachments.isEmpty)

        // A guess from the header does not overwrite what is known from the body.
        var guess = header("a", preview: ""); guess.hasAttachments = true
        try await box.changes([guess])
        #expect(try await box.store.message(a).fetch()?.row.hasAttachments == false)
        #expect(try await box.store.message(a).fetch()?.row.preview == "one")

        try await box.changes(removing: ["a"])
        #expect(try await box.store.message(a).fetch() == nil)
        #expect(!exists(second.rawURL))
        let other = try #require(try await box.store.message(b).fetch()?.body)
        #expect(exists(other.rawURL))

        try await box.store.removeAccount(box.account)
        #expect(!exists(other.rawURL))
        let leftovers = try await box.store.read { db in
            try ["mailbox", "message", "message_mailbox", "thread", "thread_reference", "body", "attachment", "sync_state",
                 "message_fts", "file_garbage"].map { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)")! }
        }
        #expect(leftovers.allSatisfy { $0 == 0 })
    }

    @Test func savingBodyOfMissingMessageLeavesNoFiles() async throws {
        let box = try await makeBox()
        await #expect(throws: StoreError.messageNotFound) {
            try await box.store.saveBody(raw: Data(), content: Self.content("x"), message: .init(rawValue: 5), account: box.account)
        }
        let account = box.store.filesDirectory.appending(path: "\(box.account.rawValue)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: account.path()).isEmpty)
    }

    @Test func garbageLeftByCrashIsCollectedOnOpen() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var raw: URL!
        do {
            let box = try await makeBox(store: try Store.open(directory: directory))
            try await box.page([header("a")])
            let id = try #require(try await box.list().first?.id)
            try await box.store.saveBody(raw: Data("raw".utf8), content: Self.content("x"), message: id, account: box.account)
            raw = try #require(try await box.store.message(id).fetch()?.body?.rawURL)
            // Bypassing Store.write: the transaction went through but it never got to deleting the files.
            try await box.store.writer.write { try $0.execute(sql: "DELETE FROM message") }
            #expect(exists(raw))
        }
        _ = try Store.open(directory: directory)
        #expect(!exists(raw))
    }

    @Test func safeFilenames() {
        #expect(Store.safeFilename("a/b:c\\d.txt") == "a_b_c_d.txt")
        #expect(Store.safeFilename("..") == "attachment")
        let long = Store.safeFilename(String(repeating: "ж", count: 400) + ".pdf")
        #expect(long.utf8.count <= 200 && long.hasSuffix(".pdf"))
    }

    @Test func fullTextSearch() async throws {
        let box = try await makeBox()
        try await box.page([
            header("a", date: 1, subject: "Встреча в четверг", from: .init(name: "Иван Петров", email: "ivan@example.ru")),
            header("b", date: 2, subject: "Café plans", preview: "See you there"),
        ])
        func find(_ text: String) async throws -> [String] {
            try await box.store.match(text, in: box.account).fetch().map(\.subject)
        }
        #expect(try await find("ВСТРЕЧА") == ["Встреча в четверг"])
        #expect(try await find("петр четв") == ["Встреча в четверг"])
        #expect(try await find("cafe") == ["Café plans"])
        #expect(try await find("there") == ["Café plans"])
        #expect(try await find("бюджет").isEmpty)
        #expect(try await find("\"(*").isEmpty)
        let id = try #require(try await box.list().last?.id)
        try await box.store.saveBody(raw: Data(), content: Self.content("Обсудим бюджет"), message: id, account: box.account)
        #expect(try await find("бюджет") == ["Встреча в четверг"])
        // Updating the header changes the index but does not lose the message text.
        try await box.changes([header("a", date: 1, subject: "Перенос")])
        #expect(try await find("четверг").isEmpty)
        #expect(try await find("перенос бюджет") == ["Перенос"])
        try await box.changes(removing: ["a"])
        #expect(try await find("бюджет").isEmpty)
    }
}

@Suite struct Normalizer {
    static let fold: Store.TextNormalizer = { $0.lowercased().replacingOccurrences(of: "ё", with: "е") }

    @Test func foldsIndexAndQuery() async throws {
        let box = try await makeBox(store: try Store.inMemory(textNormalizer: Self.fold))
        try await box.page([header("a", subject: "Отчёт", from: .init(name: "Пётр", email: "p@x"), preview: "Счёт")])
        let id = try #require(try await box.list().first?.id)
        try await box.store.saveBody(raw: Data(), content: BodiesAndSearch.content("Ещё"), message: id, account: box.account)
        for word in ["отчет", "Отчёт", "петр", "счет", "еще"] {
            #expect(try await box.store.match(word, in: box.account).fetch().count == 1, "\(word)")
        }
        #expect(try await box.store.match(expression: "subject : \"отчет\"*", in: box.account).fetch().count == 1)
        #expect(try await box.store.match(expression: "preview : \"отчет\"", in: box.account).fetch().isEmpty)
        // The original text is shown.
        #expect(try await box.list().first?.subject == "Отчёт")
    }

    @Test func reindexesFromBaseTables() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let box = try await makeBox(store: try Store.open(directory: directory))
            try await box.page([header("a", subject: "Отчёт"), header("b", subject: "Other")])
            let id = try #require(try await box.list().first { $0.subject == "Отчёт" }?.id)
            let htmlOnly = BodyContent(html: "<p>Ещё</p>", text: nil, searchText: "Ещё", preview: "", parts: [])
            try await box.store.saveBody(raw: Data(), content: htmlOnly, message: id, account: box.account)
        }
        let store = try Store.open(directory: directory, textNormalizer: Self.fold)
        let account = try #require(try await store.accounts().fetch().first?.id)
        #expect(try await store.match("отчёт", in: account).fetch().isEmpty)
        try await store.reindexFullText()
        #expect(try await store.match("отчёт еще", in: account).fetch().map(\.subject) == ["Отчёт"])
        #expect(try await store.match("other", in: account).fetch().count == 1)
    }
}

@Suite struct Observation {
    @Test func writesWakeTheRightObservers() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for store in [try Store.inMemory(), try Store.open(directory: directory)] {
            let box = try await makeBox(store: store)
            try await box.page([header("a", read: false), header("w", in: ["work"])])
            let a = try #require(try await box.list().first?.id)

            async let list = firstValue(box.store.messages(in: box["inbox"], limit: 50)) { $0.count == 2 }
            async let ids = firstValue(box.store.messageIDs(in: box["inbox"])) { $0.count == 2 }
            async let message = firstValue(box.store.message(a)) { $0?.row.isRead == true && $0?.bodyState == .loaded }
            async let boxes = firstValue(box.store.mailboxes(of: box.account)) { $0.first?.unreadCount == 0 && $0.first?.totalCount == 2 }
            async let pending = firstValue(box.store.pendingActions(of: box.account)) { $0.count == 1 }
            async let thread = firstValue(box.store.message(a)) { $0?.row.threadMessageCount == 2 }
            try await Task.sleep(for: .milliseconds(50))
            try await box.store.enqueue(.setRead(true), messages: [a], account: box.account)
            try await box.store.saveBody(raw: Data(), content: BodiesAndSearch.content("x"), message: a, account: box.account)
            try await box.changes([header("b", refs: ["a@x"])])
            _ = try await (list, ids, message, boxes, pending, thread)

            // A cascading delete is visible too.
            async let gone = firstValue(box.store.message(a)) { $0 == nil }
            async let empty = firstValue(box.store.messageIDs(in: box["inbox"])) { $0.count == 1 }
            try await Task.sleep(for: .milliseconds(50))
            try await box.changes(removing: ["a"])
            _ = try await (gone, empty)
        }
    }

    @Test func unrelatedWritesDoNotWake() async throws {
        let box = try await makeBox()
        try await box.page([header("a"), header("w", in: ["work"])])
        let a = try #require(try await box.list().first?.id)
        let w = try #require(try await box.list("work").first?.id)
        // Count the reads themselves, not the emitted values: repeats are dropped.
        let reads = ReadCounter()
        let inner = box.store.message(a)
        let query = StoreQuery<MessageDetail?>(reader: inner.reader, regions: inner.regions) { db in
            reads.increment()
            return try inner.perform(db)
        }
        let task = Task { for try await _ in query.values {} }
        try await Task.sleep(for: .milliseconds(100))
        let before = reads.count
        #expect(before > 0)
        // A flag, a body and a cursor: all unrelated.
        try await box.store.enqueue(.setRead(false), messages: [w], account: box.account)
        try await box.store.saveBody(raw: Data(), content: BodiesAndSearch.content("x"), message: w, account: box.account)
        try await box.store.setCursor(SyncCursor(rawValue: Data([1])), of: .account, account: box.account)
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.count == before)
        task.cancel()
    }

    final class ReadCounter: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func increment() { value.withLock { $0 += 1 } }
    }
}

@Suite struct Threads {
    @Test func listShowsAThreadOnce() async throws {
        let box = try await makeBox(.labels)
        try await box.page([header("a", date: 1, thread: "T"), header("b", date: 2, read: false, thread: "T"), header("c", date: 3, thread: "U"),
                            header("d", date: 4, thread: "T"), header("e", in: ["work"], date: 5, thread: "T")])
        let rows = try await box.list(), groups = ListConversation.group(rows)
        #expect(groups.map { $0.messages.map(\.date.timeIntervalSince1970) } == [[4, 2, 1], [3]])
        #expect(groups[0].row.id == rows[0].id && !groups[0].row.isRead && groups[1].row.isRead)
        #expect(ListConversation.group(rows, byThread: false).count == 4)
        // Only what is in this container.
        let thread = try #require(rows[0].threadID)
        #expect(try await box.store.messages(inThread: thread, mailbox: box["inbox"]).fetch().map(\.id) == groups[0].messages.map(\.id))
    }

    @Test func buildsFromReferencesInAnyOrder() async throws {
        let box = try await makeBox(.folders)
        // Replies arrive before the original message, and only "b" connects "c" and "d".
        try await box.page([header("d", date: 4, subject: "Re: Hi", refs: ["b@x"]),
                            header("c", date: 3, subject: "Re: Hi", refs: ["a@x"]),
                            header("z", date: 9, subject: "Other")])
        #expect(Set(try await box.list().map(\.threadID)).count == 3)
        try await box.page([header("b", date: 2, subject: "Re: Hi", refs: ["a@x"]), header("a", date: 1, subject: "Hi")])
        let rows = try await box.list().filter { $0.subject != "Other" }
        #expect(Set(rows.map(\.threadID)).count == 1)
        #expect(rows.allSatisfy { $0.threadMessageCount == 4 })
        let id = try #require(rows[0].threadID)
        let thread = try #require(try await box.store.thread(id).fetch())
        #expect(thread.subject == "Hi" && thread.messageCount == 4 && thread.lastDate == Date(timeIntervalSince1970: 4))
        #expect(try await box.store.messages(inThread: id).fetch().map(\.date.timeIntervalSince1970) == [1, 2, 3, 4])
        // A copy of the same message in another folder does not lengthen the thread.
        try await box.page([header("copy", in: ["work"], date: 1, subject: "Hi", rfc: "a@x")])
        #expect(try await box.store.thread(id).fetch()?.messageCount == 4)
    }

    @Test func usesServerThreads() async throws {
        let box = try await makeBox(.labels)
        try await box.page([header("a", thread: "T"), header("b", thread: "T"), header("c", refs: ["a@x"], thread: "U")])
        #expect(Set(try await box.list().map(\.threadID)).count == 2)
        try await box.changes(removing: ["c"])
        #expect(try await box.store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM thread") } == 1)
    }
}

@Suite struct Moves {
    /// A move in folder mode keeps the MessageID and the body, in whatever order the halves arrive.
    @Test(arguments: [true, false]) func externalMoveIsStitched(removalFirst: Bool) async throws {
        let box = try await makeBox(.folders)
        try await box.page([header("inbox;1", rfc: "r@x")])
        let id = try #require(try await box.list().first?.id)
        try await box.store.saveBody(raw: Data("raw".utf8), content: BodiesAndSearch.content("x"), message: id, account: box.account)
        let moved = header("work;1", in: ["work"], read: false, rfc: "r@x")
        if removalFirst {
            try await box.changes(removing: ["inbox;1"])
            #expect(try await box.list().isEmpty)
            try await box.changes([moved])
        } else {
            try await box.changes([moved])
            try await box.changes(removing: ["inbox;1"])
        }
        #expect(try await box.list().isEmpty)
        #expect(try await box.list("work").map(\.id) == [id])
        let detail = try #require(try await box.store.message(id).fetch())
        #expect(detail.bodyState == .loaded && !detail.row.isRead && detail.row.threadMessageCount == 1)
        // A late page with the old id does not bring the message back.
        try await box.page([header("inbox;1", rfc: "r@x")])
        #expect(try await box.list().isEmpty)
        #expect(try await box.item("work").unreadCount == 1)
        #expect(try await box.item("inbox").totalCount == 0)
    }

    /// A copy came through synchronization and both are alive; if one is then deleted, the other does not
    /// change its identity.
    @Test(arguments: [true, false]) func copiesStaySeparate(viaChanges: Bool) async throws {
        let box = try await makeBox(.folders)
        try await box.page([header("inbox;1", rfc: "r@x")])
        let copyHeader = header("work;1", in: ["work"], rfc: "r@x")
        if viaChanges {
            try await box.changes([copyHeader])
            try await box.store.separateTwins(in: box["inbox"], before: Date().addingTimeInterval(1))
        } else {
            try await box.page([copyHeader], in: "work")
        }
        #expect(try await box.list().count == 1)
        let copy = try await box.list("work")
        #expect(copy.count == 1)
        try await box.changes(removing: ["inbox;1"])
        #expect(try await box.list("work") == copy)
    }

    @Test func lostMessagesArePurged() async throws {
        let box = try await makeBox(.folders)
        try await box.page([header("inbox;1")])
        let id = try #require(try await box.list().first?.id)
        try await box.changes(removing: ["inbox;1", "never;seen"])
        #expect(try await box.store.message(id).fetch() != nil)
        try await box.store.purgeLost(before: Date().addingTimeInterval(1), account: box.account)
        #expect(try await box.store.message(id).fetch() == nil)
    }
}

@Suite struct Performance {
    @Test func fiftyThousandMessages() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let box = try await makeBox(store: try Store.open(directory: directory))
        let clock = ContinuousClock()
        let insert = try await clock.measure {
            for start in stride(from: 0, to: 50_000, by: 1000) {
                try await box.page((start..<start + 1000).map {
                    header("m\($0)", date: Double($0), subject: "Message \($0)", read: $0 % 3 != 0, thread: "t\($0 / 2)")
                })
            }
        }
        let inbox = box["inbox"], store = box.store
        _ = try store.messages(in: inbox, limit: 50).fetchNow()
        let first = try clock.measure { try #require(try store.messages(in: inbox, limit: 50).fetchNow().count == 50) }
        let middle = ListCursor(date: 25_000_000, id: 0)
        let deep = try clock.measure { try #require(try store.messages(in: inbox, limit: 50, after: middle).fetchNow().count == 50) }
        let ids = try clock.measure { try #require(try store.messageIDs(in: inbox).fetchNow().count == 50_000) }
        let id = try store.messages(in: inbox, limit: 1).fetchNow()[0].id
        let action = try await clock.measure { try await store.enqueue(.setRead(false), messages: [id], account: box.account) }
        print("50k: insert \(insert), first page \(first), deep page \(deep), all ids \(ids), action \(action)")
        #expect(insert < .seconds(90))
        #expect(first < .milliseconds(50))
        #expect(deep < .milliseconds(50))
        #expect(ids < .milliseconds(500))
        #expect(action < .milliseconds(100))
    }
}

@Suite struct BodyBatches {
    private func body(_ message: MessageID, _ text: String = "text") -> DownloadedBody {
        DownloadedBody(message: message, raw: Data(text.utf8), content: BodiesAndSearch.content(text))
    }

    @Test func missingAndLoadedMessagesDoNotSpoilABatch() async throws {
        let box = try await makeBox()
        try await box.page([header("a", date: 3), header("b", date: 2), header("c", date: 1)])
        let ids = try await box.list().map(\.id), missing = MessageID(rawValue: 999)
        try await box.store.saveBody(raw: Data("first".utf8), content: BodiesAndSearch.content("first"), message: ids[0], account: box.account)
        let unreadable = DownloadedBody(message: ids[2], raw: Data("?".utf8), content: nil)
        let gone = try await box.store.saveBodies([body(ids[0]), body(missing), body(ids[1]), unreadable], account: box.account)
        #expect(gone == [missing])
        #expect(try await box.store.message(ids[0]).fetch()?.body?.text == "first")
        #expect(try await box.store.message(ids[1]).fetch()?.body?.text == "text")
        #expect(try await box.store.message(ids[2]).fetch()?.bodyState == .failed)
        // The files of the two that were not needed are gone.
        let account = box.store.filesDirectory.appending(path: "\(box.account.rawValue)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: account.path()).count == 3)
    }

    /// The list reads its rows again once for a batch, and shows a change only if a row differs.
    @Test func batchIsOneChangeOfTheList() async throws {
        let box = try await makeBox()
        try await box.page((1...40).map { header("m\($0)", date: Double($0)) })
        let ids = try await box.list().map(\.id)
        let reads = Mutex(0), values = Mutex(0), list = box.store.messages(in: box["inbox"], limit: 1000)
        let counted = StoreQuery(reader: list.reader, regions: list.regions) { db in
            reads.withLock { $0 += 1 }
            return try list.perform(db)
        }
        let watching = Task { for try await _ in counted.values { values.withLock { $0 += 1 } } }
        defer { watching.cancel() }
        while values.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(2)) }
        try await Task.sleep(for: .milliseconds(50))

        // Nothing in the rows differs.
        var before = reads.withLock { $0 }
        try await box.store.saveBodies(ids.prefix(20).map { body($0) }, account: box.account)
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.withLock { $0 } - before <= 1)
        #expect(values.withLock { $0 } == 1)

        // Every row gets an attachment.
        before = reads.withLock { $0 }
        let part = BodyContent.Part(id: "2", filename: "a.pdf", mimeType: "application/pdf", contentID: nil, isInline: false, data: Data("pdf".utf8))
        try await box.store.saveBodies(ids.suffix(20).map {
            DownloadedBody(message: $0, raw: Data(), content: BodiesAndSearch.content("x", parts: [part]))
        }, account: box.account)
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.withLock { $0 } - before == 1)
        #expect(values.withLock { $0 } == 2)
        #expect(try await box.list().count(where: \.hasAttachments) == 20)
    }

    @Test func newestWithoutBodyUnreadFirst() async throws {
        let box = try await makeBox()
        try await box.page([header("a", date: 5), header("b", date: 4, read: false), header("c", date: 3), header("d", date: 2, read: false),
                            header("e", date: 1, read: false)])
        let ids = try await box.list().map(\.id)
        #expect(try await box.store.messagesWithoutBody(newest: 4, in: box["inbox"]) == [ids[1], ids[3], ids[0], ids[2]])
        try await box.store.saveBodies([body(ids[1])], account: box.account)
        #expect(try await box.store.messagesWithoutBody(newest: 4, in: box["inbox"]) == [ids[3], ids[0], ids[2]])
    }
}
