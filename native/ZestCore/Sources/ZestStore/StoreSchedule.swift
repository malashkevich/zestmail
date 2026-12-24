import Foundation
import GRDB
import ZestCore

// What has to happen at a certain time: a snoozed conversation returns, a sent message has got no reply, a message goes
// out. One table for all three; the engine looks after it (SyncEngine+Schedule).
//
// Times are absolute moments, so neither the time zone nor the clock's jumps change what is stored. A conversation is
// remembered by one of its messages: threads get merged and rebuilt, and a message can come back with another local id, so
// its Message-ID is kept too.

public struct ScheduledItem: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable { case snooze, reminder, send }
    public enum State: String, Sendable {
        case waiting
        /// Only for `send`: it is too late to send without asking, or it could not be sent.
        case late
        /// The conversation is back at the top of the inbox.
        case returned
    }
    public enum Reason: String, Sendable {
        /// The time has come.
        case due
        /// Somebody replied to a snoozed conversation.
        case reply
        /// Nobody replied to a sent message.
        case noReply
    }
    public var id: Int64
    public var kind: Kind
    public var state: State
    public var due: Date
    /// nil for `send`, and while the sent message has not come from the server yet.
    public var message: MessageID?
    public var thread: ThreadID?
    public var draft: DraftID?
    public var subject: String
    /// Who the conversation or the message is with.
    public var people: [EmailAddress]
    public var returnedAt: Date?
    public var reason: Reason?
    /// The user has looked at the returned conversation.
    public var isSeen: Bool
    /// Why a message was not sent.
    public var problem: String?

    /// The conversation in a list.
    public var conversation: ListConversation.ID? { thread.map { .thread($0) } ?? message.map { .message($0) } }
}

/// A conversation at the top of the inbox: its messages there, or, for a reminder, the sent message if there are none.
public struct ReturnedConversation: Hashable, Sendable {
    public var item: ScheduledItem
    /// Newest first.
    public var rows: [MessageRow]
}

/// A row of the table as it was, to put it back.
package struct ScheduledRecord: Hashable, Sendable {
    /// Stays the same: an earlier Undo may refer to it.
    var id: Int64
    var kind: String, state: String, due: Int64, created: Int64, message: MessageID?, remoteID: String?, rfcID: String?
    var returnedAt: Int64?, reason: String?, isSeen: Bool
}

/// What has come due.
package struct DueWork: Sendable {
    package struct Return: Sendable {
        package var item: Int64
        package var messages: [MessageID]
        package var reason: ScheduledItem.Reason
        /// The message the notification is about.
        package var anchor: MessageID
    }
    package var returns: [Return] = []
    package var sends: [DraftID] = []
    /// A reminder is due, but only a fresh synchronization can tell that nobody has replied.
    package var needsSync = false
}

extension Store {
    // MARK: - For the interface

    /// Everything that waits, asks or has returned, the nearest first.
    public func schedule(of account: AccountID) -> StoreQuery<[ScheduledItem]> {
        query { db in try Self.items(db, "s.account_id = ?", [account]) }
    }

    /// What stands at the top of the inbox regardless of its date, the latest first.
    public func returned(of account: AccountID) -> StoreQuery<[ReturnedConversation]> {
        query { db in
            let items = try Self.items(db, "s.account_id = ? AND s.state = 'returned'", [account])
            guard !items.isEmpty else { return [] }
            let held = try Self.held(of: account, db)
            return try items.compactMap { item in
                guard let anchor = item.message else { return nil }
                var rows = try Self.rows(db, of: anchor, in: "b.role = 'inbox'", account, except: held)
                if rows.isEmpty, item.kind == .reminder {
                    rows = try Row.fetchAll(db, sql: """
                        SELECT \(MessageRow.columns) FROM message m LEFT JOIN thread t ON t.id = m.thread_id
                        WHERE m.id = ? AND m.detached_at IS NULL AND NOT EXISTS (
                            SELECT 1 FROM message_mailbox mm JOIN mailbox b ON b.id = mm.mailbox_id
                            WHERE mm.message_id = m.id AND b.role IN ('trash', 'junk'))
                        """, arguments: [anchor]).map(MessageRow.init(row:))
                }
                return rows.isEmpty ? nil : ReturnedConversation(item: item, rows: rows)
            }.sorted { ($0.item.returnedAt ?? .distantPast) > ($1.item.returnedAt ?? .distantPast) }
        }
    }

    private static func items(_ db: Database, _ condition: String, _ arguments: StatementArguments) throws -> [ScheduledItem] {
        try Row.fetchAll(db, sql: """
            SELECT s.*, m.thread_id, m.subject, m.from_json, m.to_json, d.content_json
            FROM scheduled_item s LEFT JOIN message m ON m.id = s.message_id LEFT JOIN draft d ON d.id = s.draft_id
            WHERE \(condition) ORDER BY s.due_at, s.id
            """, arguments: arguments).compactMap { row in
            guard let kind = ScheduledItem.Kind(rawValue: row["kind"]), let state = ScheduledItem.State(rawValue: row["state"]) else { return nil }
            let content = try (row["content_json"] as String?).map { try DatabaseJSON.decode(DraftContent.self, from: $0) }
            let people = try (row[kind == .snooze ? "from_json" : "to_json"] as String?).map { try DatabaseJSON.decode([EmailAddress].self, from: $0) }
            return ScheduledItem(id: row["id"], kind: kind, state: state, due: Date(databaseMillis: row["due_at"]), message: row["message_id"],
                                 thread: row["thread_id"], draft: row["draft_id"], subject: content?.subject ?? row["subject"] ?? "",
                                 people: content?.recipients ?? people ?? [],
                                 returnedAt: (row["returned_at"] as Int64?).map { Date(databaseMillis: $0) },
                                 reason: (row["reason"] as String?).flatMap(ScheduledItem.Reason.init(rawValue:)),
                                 isSeen: row["is_seen"], problem: row["problem"])
        }
    }

    /// What waits in the Screener. For the user it is not in Inbox, so it neither returns a conversation nor goes with it.
    private static func held(of account: AccountID, _ db: Database) throws -> Screened {
        try inbox(of: account, in: db).map { try screened(in: $0, db) } ?? Screened()
    }

    /// Messages of the conversation in containers of this kind, newest first.
    private static func rows(_ db: Database, of anchor: MessageID, in condition: String, _ account: AccountID,
                             except held: Screened = Screened()) throws -> [MessageRow] {
        try Row.fetchAll(db, sql: """
            SELECT DISTINCT \(MessageRow.columns) FROM message a
            JOIN message m ON m.id = a.id OR m.thread_id = a.thread_id
            JOIN message_mailbox mm ON mm.message_id = m.id JOIN mailbox b ON b.id = mm.mailbox_id
            LEFT JOIN thread t ON t.id = m.thread_id
            WHERE a.id = ? AND b.account_id = ? AND \(condition) AND m.detached_at IS NULL \(held.condition("m.id"))
            ORDER BY m.date DESC, m.id DESC
            """, arguments: [anchor, account] + held.arguments).map(MessageRow.init(row:))
    }

    // MARK: - Snooze and reminders

    /// The conversations of these messages: what can be snoozed in each, newest first. Nothing that is thrown away or
    /// written by the user, and with folders nothing that is not received mail.
    package func snoozable(_ ids: [MessageID], account: AccountID) async throws -> [[MessageID]] {
        try await read { db in
            let kind = try String.fetchOne(db, sql: "SELECT container_kind FROM account WHERE id = ?", arguments: [account])
            let excluded = kind == ContainerKind.folders.rawValue ? "'trash', 'junk', 'sent', 'drafts'" : "'trash', 'junk', 'drafts'"
            var groups: [[MessageID]] = [], seen = Set<MessageID>()
            let asked = Set(ids), held = try Self.held(of: account, db)
            for id in ids where !seen.contains(id) {
                // The rest of the conversation in the inbox goes along, even if the list does not show it.
                let rows = try Self.rows(db, of: id, in: "1", account, except: held).filter { row in
                    let roles = try String.fetchAll(db, sql: """
                        SELECT COALESCE(b.role, '') FROM message_mailbox mm JOIN mailbox b ON b.id = mm.mailbox_id WHERE mm.message_id = ?
                        """, arguments: [row.id])
                    guard !row.isDraft, asked.contains(row.id) || roles.contains("inbox") else { return false }
                    return !roles.contains { excluded.contains("'\($0)'") }
                }.map(\.id)
                seen.insert(id)
                seen.formUnion(rows)
                if !rows.isEmpty { groups.append(rows) }
            }
            return groups
        }
    }

    /// Puts down when these conversations return. What was planned for them before is replaced.
    /// - Parameter anchors: the newest message of each.
    package func addSnoozes(_ anchors: [MessageID], due: Date, now: Date, account: AccountID) async throws -> (added: [Int64], removed: [ScheduledRecord]) {
        try await write { db in
            let removed = try Self.takeItems(db, anchors, kinds: [.snooze], account) + Self.takeItems(db, anchors, kinds: [.reminder], account, onlyReturned: true)
            return (try anchors.map { try Self.insert(db, .snooze, message: $0, due: due, now: now, account) }, removed)
        }
    }

    /// Reminds of the conversation unless somebody replies. nil if the latest message in it is not the user's: a reply is
    /// there already.
    package func addReminder(_ message: MessageID, due: Date, now: Date, account: AccountID) async throws -> Int64? {
        let own = try await ownAddresses(of: account)
        return try await write { db in
            let rows = try Self.rows(db, of: message, in: "COALESCE(b.role, '') NOT IN ('trash', 'junk', 'drafts')", account).filter { !$0.isDraft }
            guard let latest = rows.first, Self.isOwn(latest, own) else { return nil }
            _ = try Self.takeItems(db, [latest.id], kinds: [.reminder], account)
            return try Self.insert(db, .reminder, message: latest.id, due: due, now: now, account)
        }
    }

    /// The same for a message that is on its way: it is known only by its Message-ID.
    package func addReminder(rfcMessageID: String, draft: DraftID, due: Date?, now: Date, account: AccountID) async throws {
        try await write { db in
            try Self.dropReminder(db, ofOutgoing: draft)
            guard let due else { return }
            try db.execute(sql: """
                INSERT INTO scheduled_item (account_id, kind, state, due_at, created_at, rfc_message_id) VALUES (?, 'reminder', 'waiting', ?, ?, ?)
                """, arguments: [account, due.databaseMillis, now.databaseMillis, rfcMessageID])
        }
    }

    /// The message was not sent after all.
    static func dropReminder(_ db: Database, ofOutgoing draft: DraftID) throws {
        try db.execute(sql: """
            DELETE FROM scheduled_item WHERE kind = 'reminder' AND state = 'waiting' AND message_id IS NULL
              AND (account_id, rfc_message_id) IN (SELECT account_id, rfc_message_id FROM outbox WHERE draft_id = ?)
            """, arguments: [draft])
    }

    /// The server may have given the sent message another Message-ID.
    package func messageSent(_ rfcMessageID: String, as remoteID: RemoteMessageID, account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE scheduled_item SET remote_id = ? WHERE account_id = ? AND rfc_message_id = ? AND message_id IS NULL",
                           arguments: [remoteID.rawValue, account, rfcMessageID])
        }
    }

    /// Forgets what is planned for these conversations. The result can be put back.
    package func removeSchedule(of messages: [MessageID], kinds: [ScheduledItem.Kind], account: AccountID, onlyReturned: Bool = false) async throws -> [ScheduledRecord] {
        try await write { db in try Self.takeItems(db, messages, kinds: kinds, account, onlyReturned: onlyReturned) }
    }

    package func restoreSchedule(removing added: [Int64], inserting removed: [ScheduledRecord], account: AccountID) async throws {
        try await write { db in
            for id in added { try db.execute(sql: "DELETE FROM scheduled_item WHERE id = ? AND account_id = ?", arguments: [id, account]) }
            for item in removed {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO scheduled_item (id, account_id, kind, state, due_at, created_at, message_id, remote_id, rfc_message_id, returned_at, reason, is_seen)
                    VALUES (?, ?, ?, ?, ?, ?, (SELECT id FROM message WHERE id = ?), ?, ?, ?, ?, ?)
                    """, arguments: [item.id, account, item.kind, item.state, item.due, item.created, item.message, item.remoteID, item.rfcID,
                                     item.returnedAt, item.reason, item.isSeen])
            }
        }
    }

    package func removeScheduledItem(_ id: Int64, account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "DELETE FROM scheduled_item WHERE id = ? AND account_id = ? AND kind <> 'send'", arguments: [id, account])
        }
    }

    package func markReturnedSeen(_ messages: [MessageID], account: AccountID) async throws {
        try await write { db in
            for message in messages {
                try db.execute(sql: """
                    UPDATE scheduled_item SET is_seen = 1 WHERE account_id = ?1 AND state = 'returned' AND is_seen = 0 AND \(Self.sameConversation)
                    """, arguments: [account, message])
            }
        }
    }

    /// The item is about the conversation of the message in the second argument.
    private static let sameConversation = """
        message_id IN (SELECT x.id FROM message a JOIN message x ON x.id = a.id OR x.thread_id = a.thread_id WHERE a.id = ?2)
        """

    private static func takeItems(_ db: Database, _ messages: [MessageID], kinds: [ScheduledItem.Kind], _ account: AccountID,
                                  onlyReturned: Bool = false) throws -> [ScheduledRecord] {
        var taken: [ScheduledRecord] = []
        let list = kinds.map { "'\($0.rawValue)'" }.joined(separator: ", ")
        for message in messages {
            let condition = "account_id = ?1 AND kind IN (\(list)) AND \(sameConversation)" + (onlyReturned ? " AND state = 'returned'" : "")
            taken += try Row.fetchAll(db, sql: "SELECT * FROM scheduled_item WHERE \(condition)", arguments: [account, message]).map { row in
                ScheduledRecord(id: row["id"], kind: row["kind"], state: row["state"], due: row["due_at"], created: row["created_at"], message: row["message_id"],
                                remoteID: row["remote_id"], rfcID: row["rfc_message_id"], returnedAt: row["returned_at"],
                                reason: row["reason"], isSeen: row["is_seen"])
            }
            try db.execute(sql: "DELETE FROM scheduled_item WHERE \(condition)", arguments: [account, message])
        }
        return taken
    }

    private static func insert(_ db: Database, _ kind: ScheduledItem.Kind, message: MessageID, due: Date, now: Date, _ account: AccountID) throws -> Int64 {
        try db.execute(sql: """
            INSERT INTO scheduled_item (account_id, kind, state, due_at, created_at, message_id, rfc_message_id)
            VALUES (?1, ?2, 'waiting', ?3, ?4, ?5, (SELECT rfc_message_id FROM message WHERE id = ?5))
            """, arguments: [account, kind.rawValue, due.databaseMillis, now.databaseMillis, message])
        return db.lastInsertedRowID
    }

    private static func isOwn(_ row: MessageRow, _ own: Set<String>) -> Bool {
        row.from.first.map { own.contains(addressKey($0.email)) } ?? false
    }

    // MARK: - Send later

    /// The draft waits for its time: it is closed, and saved to the server like any other. A second call changes the time.
    package func scheduleDraft(_ id: DraftID, due: Date, now: Date) async throws {
        try await write { db in
            guard let account = try AccountID.fetchOne(db, sql: """
                SELECT account_id FROM draft d WHERE id = ? AND is_finished = 0 AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.draft_id = d.id)
                """, arguments: [id]) else { throw StoreError.draftNotFound }
            try db.execute(sql: """
                INSERT INTO scheduled_item (account_id, kind, state, due_at, created_at, draft_id) VALUES (?1, 'send', 'waiting', ?2, ?3, ?4)
                ON CONFLICT (draft_id) DO UPDATE SET due_at = ?2, state = 'waiting', problem = NULL
                """, arguments: [account, due.databaseMillis, now.databaseMillis, id])
            try db.execute(sql: "UPDATE draft SET is_open = 0 WHERE id = ?", arguments: [id])
        }
    }

    /// true if the draft was waiting for its time.
    package func unscheduleDraft(_ id: DraftID) async throws -> Bool {
        try await write { db in
            try db.execute(sql: "DELETE FROM scheduled_item WHERE draft_id = ?", arguments: [id])
            return db.changesCount > 0
        }
    }

    package func holdDraft(_ id: DraftID, problem: String?) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE scheduled_item SET state = 'late', problem = ? WHERE draft_id = ?", arguments: [problem, id])
        }
    }

    // MARK: - What is due

    /// Looks through what waits. Tidies up what no longer makes sense and says what the engine has to do.
    /// - Parameters:
    ///   - syncedAsOf: the moment up to which all mail is known; nil if there has been no synchronization yet.
    ///   - lateAfter: a message that is later than this is not sent without asking. nil: always sent.
    package func dueWork(now: Date, syncedAsOf: Date?, lateAfter: TimeInterval?, account: AccountID) async throws -> DueWork {
        let hasAny = try await read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM scheduled_item WHERE account_id = ?)", arguments: [account]) ?? false
        }
        guard hasAny else { return DueWork() }
        let own = try await ownAddresses(of: account)
        return try await write { db in
            var work = DueWork()
            try db.execute(sql: """
                UPDATE scheduled_item SET message_id = (
                    SELECT m.id FROM message m WHERE m.account_id = scheduled_item.account_id AND m.detached_at IS NULL AND m.is_draft = 0
                      AND (m.remote_id = scheduled_item.remote_id OR m.rfc_message_id = scheduled_item.rfc_message_id) ORDER BY m.id DESC LIMIT 1)
                WHERE account_id = ? AND message_id IS NULL AND draft_id IS NULL
                """, arguments: [account])
            // Whatever it was about has been gone for a month.
            try db.execute(sql: "DELETE FROM scheduled_item WHERE account_id = ? AND message_id IS NULL AND draft_id IS NULL AND due_at < ?",
                           arguments: [account, now.addingTimeInterval(-30 * 86400).databaseMillis])
            let snoozed = try AppMailbox.snoozed(in: Row.fetchAll(db, sql: "\(MailboxItem.select) WHERE account_id = ?", arguments: [account])
                .map(MailboxItem.init(row:)))?.id
            let held = try Self.held(of: account, db)
            func inboxRows(_ anchor: MessageID) throws -> [MessageRow] { try Self.rows(db, of: anchor, in: "b.role = 'inbox'", account, except: held) }
            func drop(_ item: ScheduledItem) throws { try db.execute(sql: "DELETE FROM scheduled_item WHERE id = ?", arguments: [item.id]) }

            for item in try Self.items(db, "s.account_id = ? AND s.state <> 'late'", [account]) {
                let isDue = item.due <= now
                if item.kind == .send {
                    guard isDue, let draft = item.draft else { continue }
                    if let lateAfter, now.timeIntervalSince(item.due) > lateAfter {
                        try db.execute(sql: "UPDATE scheduled_item SET state = 'late' WHERE id = ?", arguments: [item.id])
                    } else {
                        work.sends.append(draft)
                    }
                    continue
                }
                guard let anchor = item.message else { continue }
                // In the middle of a move the server's answer decides where the message is.
                guard try Bool.fetchOne(db, sql: "SELECT detached_at IS NULL FROM message WHERE id = ?", arguments: [anchor]) == true else { continue }
                switch (item.kind, item.state) {
                case (.snooze, .waiting):
                    let isInInbox = try !inboxRows(anchor).isEmpty
                    guard let snoozed else {
                        // Somebody deleted the label: the messages are still there, but only this item knows about them.
                        if isDue { isInInbox ? try drop(item) : work.returns.append(.init(item: item.id, messages: [anchor], reason: .due, anchor: anchor)) }
                        continue
                    }
                    let waiting = try Self.rows(db, of: anchor, in: "b.id = \(snoozed.rawValue)", account)
                    if waiting.isEmpty {
                        // Taken out by hand, here or elsewhere. Before the time comes that can still be undone.
                        if isDue { try drop(item) }
                    } else if isDue || isInInbox {
                        work.returns.append(.init(item: item.id, messages: waiting.map(\.id), reason: isInInbox ? .reply : .due, anchor: waiting[0].id))
                    }
                case (.reminder, .waiting):
                    if try Self.hasReply(db, after: anchor, own, account) {
                        try drop(item)
                    } else if isDue {
                        if let syncedAsOf, item.due <= syncedAsOf {
                            work.returns.append(.init(item: item.id, messages: [], reason: .noReply, anchor: anchor))
                        } else {
                            work.needsSync = true
                        }
                    }
                case (_, .returned):
                    // New mail in the conversation puts it on top by itself.
                    if let at = item.returnedAt, try inboxRows(anchor)
                        .contains(where: { $0.date > at && !Self.isOwn($0, own) }) {
                        try drop(item)
                    } else if item.kind == .reminder, try Self.hasReply(db, after: anchor, own, account) {
                        try drop(item)
                    } else if item.kind == .snooze, let at = item.returnedAt, now.timeIntervalSince(at) > 86400,
                              try inboxRows(anchor).isEmpty {
                        try drop(item)
                    }
                default: break
                }
            }
            return work
        }
    }

    private static func hasReply(_ db: Database, after anchor: MessageID, _ own: Set<String>, _ account: AccountID) throws -> Bool {
        guard let sent = try Int64.fetchOne(db, sql: "SELECT date FROM message WHERE id = ?", arguments: [anchor]) else { return false }
        // The server's clock and the sender's may differ from this Mac's by a little.
        let from = Date(databaseMillis: sent).addingTimeInterval(-60)
        return try rows(db, of: anchor, in: "COALESCE(b.role, '') NOT IN ('trash', 'junk', 'drafts')", account).contains {
            $0.id != anchor && !$0.isDraft && $0.date > from && !isOwn($0, own)
        }
    }

    package func markReturned(_ id: Int64, reason: ScheduledItem.Reason, at date: Date) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE scheduled_item SET state = 'returned', reason = ?, returned_at = ?, is_seen = 0 WHERE id = ?",
                           arguments: [reason.rawValue, date.databaseMillis, id])
        }
    }

    /// The nearest moment something becomes due after `now`.
    package func nextDueDate(after now: Date, account: AccountID) async throws -> Date? {
        try await read { db in
            try Int64.fetchOne(db, sql: "SELECT MIN(due_at) FROM scheduled_item WHERE account_id = ? AND state = 'waiting' AND due_at > ?",
                               arguments: [account, now.databaseMillis]).map { Date(databaseMillis: $0) }
        }
    }
}
