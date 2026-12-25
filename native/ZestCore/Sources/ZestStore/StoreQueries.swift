import Foundation
import GRDB
import ZestCore

// Reading for the interface. Each query is a constant number of SQLite calls, without N+1.

extension Store {
    func query<Value: Sendable & Equatable>(
        regions: [any DatabaseRegionConvertible & Sendable]? = nil,
        _ perform: @escaping @Sendable (Database) throws -> Value
    ) -> StoreQuery<Value> {
        StoreQuery(reader: writer, regions: regions, perform: perform)
    }

    // MARK: Accounts and containers

    /// In the order they were added.
    public func accounts() -> StoreQuery<[Account]> {
        query { db in
            try Row.fetchAll(db, sql: "SELECT id, kind, email, display_name, backend_config FROM account ORDER BY id")
                .map(Account.init(row:))
        }
    }

    /// Unread messages in the Inbox of every account; their sum is the Dock badge. The numbers are the same as in
    /// `MailboxItem.unreadCount`. An account whose containers are not loaded yet has 0.
    public func inboxUnreadCounts() -> StoreQuery<[AccountID: Int]> {
        query { db in
            let held = try Self.screenedUnread(db)
            var counts: [AccountID: Int] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT a.id, COALESCE((SELECT b.unread_count FROM mailbox b WHERE b.account_id = a.id AND b.role = 'inbox'
                                       ORDER BY b.position LIMIT 1), 0) AS unread
                FROM account a
                """) { counts[row["id"]] = max(0, row["unread"] - held[row["id"], default: 0]) }
            return counts
        }
    }

    /// Containers in the server's order. The tree is built by `parentID`. What waits in the Screener is not among the unread
    /// messages of Inbox.
    public func mailboxes(of account: AccountID) -> StoreQuery<[MailboxItem]> {
        query { db in
            let held = try Self.screenedUnread(db)[account, default: 0]
            return try Row.fetchAll(db, sql: "\(MailboxItem.select) WHERE account_id = ? ORDER BY position, id",
                                    arguments: [account]).map { row in
                var item = MailboxItem(row: row)
                if item.role == .inbox { item.unreadCount = max(0, item.unreadCount - held) }
                return item
            }
        }
    }

    /// Its counters include what waits in the Screener, unlike those of `mailboxes(of:)`.
    public func mailbox(_ id: MailboxID) -> StoreQuery<MailboxItem?> {
        query(regions: [Table("mailbox").filter(key: id.rawValue)]) { db in
            try Row.fetchOne(db, sql: "\(MailboxItem.select) WHERE id = ?", arguments: [id]).map(MailboxItem.init(row:))
        }
    }

    public func mailbox(of account: AccountID, role: MailboxRole) -> StoreQuery<MailboxItem?> {
        query { db in
            try Row.fetchOne(db, sql: "\(MailboxItem.select) WHERE account_id = ? AND role = ? ORDER BY position LIMIT 1",
                             arguments: [account, role.rawValue]).map(MailboxItem.init(row:))
        }
    }

    public func paging(of mailbox: MailboxID) -> StoreQuery<MailboxPaging> {
        query(regions: [Table("mailbox_paging").filter(key: mailbox.rawValue)]) { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT first_page_loaded, reached_end FROM mailbox_paging WHERE mailbox_id = ?
                """, arguments: [mailbox])
            return MailboxPaging(firstPageLoaded: row?["first_page_loaded"] ?? false,
                                 reachedEnd: row?["reached_end"] ?? false)
        }
    }

    // MARK: Message list

    /// The container's rows, newest first.
    /// - Parameter after: `cursor` of the last row of the previous page; nil means from the very top.
    ///
    /// For a growing list it is convenient to observe one query with an increasing `limit`. There are no
    /// messages older than the loaded pages here: there would be unnoticeable gaps between them and the rest.
    ///
    /// Inbox does not have the messages that wait in the Screener, see `screenedSenders(of:)`.
    public func messages(in mailbox: MailboxID, limit: Int, after: ListCursor? = nil) -> StoreQuery<[MessageRow]> {
        query { db in
            var arguments: StatementArguments = [mailbox]
            var condition = "mm.mailbox_id = ?1 AND \(Self.isLoaded("mm.date", in: "?1"))"
            if let after {
                condition += " AND (mm.date, mm.message_id) < (?, ?)"
                arguments += [after.date, after.id]
            }
            let screened = try Self.screened(in: mailbox, db)
            condition += screened.condition("mm.message_id")
            arguments += screened.arguments
            arguments += [limit]
            return try Row.fetchAll(db, sql: """
                SELECT \(MessageRow.columns) FROM message_mailbox mm
                JOIN message m ON m.id = mm.message_id LEFT JOIN thread t ON t.id = m.thread_id
                WHERE \(condition) ORDER BY mm.date DESC, mm.message_id DESC LIMIT ?
                """, arguments: arguments).map(MessageRow.init(row:))
        }
    }

    /// The same for a part of the container: those of `ids` that are in it.
    public func messages(_ ids: [MessageID], in mailbox: MailboxID) -> StoreQuery<[MessageRow]> {
        let list = Self.list(ids.map(\.rawValue))
        return query { db in
            let screened = try Self.screened(in: mailbox, db)
            return try Row.fetchAll(db, sql: """
                SELECT \(MessageRow.columns) FROM json_each(?2) j CROSS JOIN message m ON m.id = j.value
                JOIN message_mailbox mm ON mm.message_id = m.id AND mm.mailbox_id = ?1 LEFT JOIN thread t ON t.id = m.thread_id
                WHERE \(Self.isLoaded("mm.date", in: "?1")) \(screened.condition("m.id")) ORDER BY mm.date DESC, mm.message_id DESC
                """, arguments: [mailbox, list] + screened.arguments).map(MessageRow.init(row:))
        }
    }

    /// Only ids, the whole container: cheap even for tens of thousands of messages (one index is read).
    /// Together with `rows(_:)` it suits a table that fetches the visible rows itself.
    public func messageIDs(in mailbox: MailboxID) -> StoreQuery<[MessageID]> {
        query { db in
            let screened = try Self.screened(in: mailbox, db)
            return try MessageID.fetchAll(db, sql: """
                SELECT message_id FROM message_mailbox WHERE mailbox_id = ?1 AND \(Self.isLoaded("date", in: "?1"))
                \(screened.condition("message_id")) ORDER BY date DESC, message_id DESC
                """, arguments: [mailbox] + screened.arguments)
        }
    }

    /// The message is not older than the boundary of the loaded part of the list, see
    /// `mailbox_paging.loaded_until`.
    static func isLoaded(_ date: String, in mailbox: String) -> String {
        """
        \(date) >= COALESCE((SELECT g.loaded_until FROM mailbox_paging g
            WHERE g.mailbox_id = \(mailbox) AND g.reached_end = 0), \(Int64.min + 1))
        """
    }

    /// Rows by id, in the order of `ids`. Messages that no longer exist are skipped.
    public func rows(_ ids: [MessageID]) -> StoreQuery<[MessageRow]> {
        query { db in
            var found: [MessageID: MessageRow] = [:]
            for chunk in ids.chunks(of: 500) {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT \(MessageRow.columns) FROM message m LEFT JOIN thread t ON t.id = m.thread_id
                    WHERE m.id IN (\(databaseQuestionMarks(count: chunk.count)))
                    """, arguments: StatementArguments(chunk))
                for row in rows { let item = try MessageRow(row: row); found[item.id] = item }
            }
            return ids.compactMap { found[$0] }
        }
    }

    // MARK: Many messages at once

    /// All conversations of the container that the list can show, newest first, also those it has not been scrolled to.
    /// A message without a thread stands for itself.
    /// - Parameter messages: only the conversations of these; nil: all.
    /// - Parameter byThread: false gives every message a row of its own.
    public func conversationKeys(in mailbox: MailboxID, among messages: [MessageID]? = nil, byThread: Bool = true) -> StoreQuery<[ConversationKey]> {
        let list = messages.map { Self.list($0.map(\.rawValue)) }
        return query { db in
            var seen = Set<ConversationKey>()
            let screened = try Self.screened(in: mailbox, db)
            return try Row.fetchAll(db, sql: """
                SELECT m.id, m.thread_id FROM message_mailbox mm JOIN message m ON m.id = mm.message_id
                WHERE mm.mailbox_id = ?1 AND \(Self.isLoaded("mm.date", in: "?1")) \(screened.condition("mm.message_id"))
                    \(list == nil ? "" : "AND mm.message_id IN (SELECT value FROM json_each(?))")
                ORDER BY mm.date DESC, mm.message_id DESC
                """, arguments: [mailbox] + screened.arguments + StatementArguments([list].compactMap { $0 })).compactMap { row in
                let key = (byThread ? row["thread_id"] as ThreadID? : nil).map(ConversationKey.thread) ?? .message(row["id"])
                return seen.insert(key).inserted ? key : nil
            }
        }
    }

    /// The messages of these conversations that are in the container, newest first.
    public func messages(ofConversations keys: [ConversationKey], in mailbox: MailboxID) -> StoreQuery<[MessageMarks]> {
        var threads: [ThreadID] = [], messages: [MessageID] = []
        for key in keys {
            switch key {
            case let .thread(id): threads.append(id)
            case let .message(id): messages.append(id)
            }
        }
        let lists = (Self.list(threads.map(\.rawValue)), Self.list(messages.map(\.rawValue)))
        return query { db in
            let screened = try Self.screened(in: mailbox, db)
            return try Row.fetchAll(db, sql: """
                SELECT m.id, m.thread_id, m.is_read, m.is_flagged FROM message m
                JOIN message_mailbox mm ON mm.message_id = m.id AND mm.mailbox_id = ?1
                WHERE m.detached_at IS NULL AND (m.thread_id IN (SELECT value FROM json_each(?2)) OR m.id IN (SELECT value FROM json_each(?3)))
                    \(screened.condition("m.id"))
                ORDER BY m.date DESC, m.id DESC
                """, arguments: [mailbox, lists.0, lists.1] + screened.arguments).map(MessageMarks.init(row:))
        }
    }

    /// The marks of these messages, in the order of `ids`. Messages that no longer exist are skipped.
    public func marks(ofMessages ids: [MessageID]) -> StoreQuery<[MessageMarks]> {
        let list = Self.list(ids.map(\.rawValue))
        return query { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, m.thread_id, m.is_read, m.is_flagged FROM json_each(?) j JOIN message m ON m.id = j.value
                WHERE m.detached_at IS NULL ORDER BY j.key
                """, arguments: [list]).map(MessageMarks.init(row:))
        }
    }

    /// Where these messages are.
    public func mailboxIDs(ofMessages ids: [MessageID]) -> StoreQuery<[MessageID: Set<MailboxID>]> {
        let list = Self.list(ids.map(\.rawValue))
        return query { db in
            var found: [MessageID: Set<MailboxID>] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT message_id, mailbox_id FROM message_mailbox WHERE message_id IN (SELECT value FROM json_each(?))
                """, arguments: [list]) { found[row["message_id"], default: []].insert(row["mailbox_id"]) }
            return found
        }
    }

    /// Every unread message of the container that is in the database and not in the Screener.
    public func unreadMessageIDs(in mailbox: MailboxID) -> StoreQuery<[MessageID]> {
        query { db in
            let screened = try Self.screened(in: mailbox, db)
            return try MessageID.fetchAll(db, sql: """
                SELECT message_id FROM message_mailbox WHERE mailbox_id = ?1 AND is_unread = 1 \(screened.condition("message_id"))
                ORDER BY date DESC, message_id DESC
                """, arguments: [mailbox] + screened.arguments)
        }
    }

    /// The number of SQL parameters is limited, the length of a JSON text is not.
    private static func list(_ ids: [Int64]) -> String { "[" + ids.map(String.init).joined(separator: ",") + "]" }

    // MARK: Message and thread

    /// The whole message. nil means it no longer exists.
    public func message(_ id: MessageID) -> StoreQuery<MessageDetail?> {
        let files = filesDirectory
        // The body and attachments are written in one transaction, so there is no need to observe the
        // attachment table.
        let regions: [any DatabaseRegionConvertible & Sendable] = [
            Table("message").filter(key: id.rawValue),
            Table("body").filter(key: id.rawValue),
            Table("message_mailbox").filter(Column("message_id") == id.rawValue).select(Column("mailbox_id")),
            Table("thread").select(Column("message_count")),
            Table("list_message").filter(key: id.rawValue),
        ]
        return query(regions: regions) { db in try MessageDetail.fetch(db, id: id, files: files) }
    }

    public func thread(_ id: ThreadID) -> StoreQuery<ThreadItem?> {
        query(regions: [Table("thread").filter(key: id.rawValue)]) { db in
            try Row.fetchOne(db, sql: "SELECT id, subject, last_date, message_count FROM thread WHERE id = ?",
                             arguments: [id])
                .map { ThreadItem(id: $0["id"], subject: $0["subject"], lastDate: Date(databaseMillis: $0["last_date"]),
                                  messageCount: $0["message_count"]) }
        }
    }

    /// Messages of the thread from all containers, oldest first.
    public func messages(inThread id: ThreadID) -> StoreQuery<[MessageRow]> {
        query { db in
            try Row.fetchAll(db, sql: """
                SELECT \(MessageRow.columns) FROM message m LEFT JOIN thread t ON t.id = m.thread_id
                WHERE m.thread_id = ? AND m.detached_at IS NULL ORDER BY m.date, m.id
                """, arguments: [id]).map(MessageRow.init(row:))
        }
    }

    /// The thread's messages that are in this container, newest first, also those the list has not been scrolled to.
    public func messages(inThread id: ThreadID, mailbox: MailboxID) -> StoreQuery<[MessageRow]> {
        query { db in
            let screened = try Self.screened(in: mailbox, db)
            return try Row.fetchAll(db, sql: """
                SELECT \(MessageRow.columns) FROM message m JOIN message_mailbox mm ON mm.message_id = m.id AND mm.mailbox_id = ?
                LEFT JOIN thread t ON t.id = m.thread_id
                WHERE m.thread_id = ? AND m.detached_at IS NULL \(screened.condition("m.id")) ORDER BY m.date DESC, m.id DESC
                """, arguments: [mailbox, id] + screened.arguments).map(MessageRow.init(row:))
        }
    }

    /// The thread as a conversation, oldest first: without Trash and Junk, and a message that has copies in several
    /// folders is there once.
    /// - Parameter open: the message being read. It is there even in Trash, and it stands for its copies.
    public func conversation(_ id: ThreadID, including open: MessageID) -> StoreQuery<[ConversationMessage]> {
        query { db in
            let found = try Row.fetchAll(db, sql: """
                SELECT \(MessageRow.columns), m.cc_json, m.rfc_message_id FROM message m LEFT JOIN thread t ON t.id = m.thread_id
                WHERE m.thread_id = ?1 AND m.detached_at IS NULL AND (m.id = ?2 OR NOT EXISTS (
                    SELECT 1 FROM message_mailbox mm JOIN mailbox b ON b.id = mm.mailbox_id
                    WHERE mm.message_id = m.id AND b.role IN ('trash', 'junk')))
                ORDER BY m.date, m.id
                """, arguments: [id, open]).map { row in
                ConversationMessage(row: try MessageRow(row: row), cc: try DatabaseJSON.decode([EmailAddress].self, from: row["cc_json"]),
                                    rfcMessageID: row["rfc_message_id"])
            }
            var seen = Set([found.first { $0.id == open }?.rfcMessageID].compactMap { $0 })
            return found.filter { message in
                guard message.id != open, let rfc = message.rfcMessageID, !rfc.isEmpty else { return true }
                return seen.insert(rfc).inserted
            }
        }
    }

    // MARK: Actions

    /// Actions not yet confirmed by the server, in order.
    public func pendingActions(of account: AccountID) -> StoreQuery<[ActionItem]> {
        actions(of: account, condition: "p.state <> 'failed'")
    }

    /// How many actions the server has not confirmed yet.
    public func pendingActionCount(of account: AccountID) -> StoreQuery<Int> {
        query { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_action WHERE account_id = ? AND state <> 'failed'",
                             arguments: [account]) ?? 0
        }
    }

    /// Actions the server refused. Their result in the database is already undone.
    public func failedActions(of account: AccountID) -> StoreQuery<[ActionItem]> {
        actions(of: account, condition: "p.state = 'failed'")
    }

    private func actions(of account: AccountID, condition: String) -> StoreQuery<[ActionItem]> {
        query { db in
            try Row.fetchAll(db, sql: """
                SELECT p.id, p.message_id, p.mutation_json, p.state, p.attempts, p.created_at,
                       p.failure_code, p.failure_message, m.subject
                FROM pending_action p JOIN message m ON m.id = p.message_id
                WHERE p.account_id = ? AND \(condition) ORDER BY p.id
                """, arguments: [account]).map(ActionItem.init(row:))
        }
    }

    // MARK: Search

    /// A simple search by all words (by word beginning) in the subject, participants, preview and text, newest
    /// first. Ranking and query parsing will come at the search stage.
    public func match(_ text: String, in account: AccountID, limit: Int = 50) -> StoreQuery<[MessageRow]> {
        let pattern = FTS5Pattern(matchingAllPrefixesIn: normalizeText(text))
        return query { db in
            guard let pattern else { return [] }
            return try Self.matches(db, expression: pattern.rawPattern, account: account, limit: limit)
        }
    }

    /// The same for a ready FTS5 MATCH expression. Columns: subject, participants, preview, body_text. The
    /// words in the expression must already be processed by `normalizeText`. A wrong expression is a read
    /// error.
    public func match(expression: String, in account: AccountID, limit: Int = 50) -> StoreQuery<[MessageRow]> {
        query { db in try Self.matches(db, expression: expression, account: account, limit: limit) }
    }

    private static func matches(_ db: Database, expression: String, account: AccountID, limit: Int) throws -> [MessageRow] {
        try Row.fetchAll(db, sql: """
            SELECT \(MessageRow.columns) FROM message_fts f
            JOIN message m ON m.id = f.rowid LEFT JOIN thread t ON t.id = m.thread_id
            WHERE message_fts MATCH ? AND m.account_id = ? AND m.detached_at IS NULL
            ORDER BY m.date DESC, m.id DESC LIMIT ?
            """, arguments: [expression, account, limit]).map(MessageRow.init(row:))
    }
}

// MARK: - Reading rows

extension Account {
    init(row: Row) {
        self.init(id: row["id"], kind: row["kind"], email: row["email"], displayName: row["display_name"],
                  backendConfig: row["backend_config"])
    }
}

extension MailboxItem {
    static let select = "SELECT id, account_id, name, kind, role, parent_id, unread_count, total_count FROM mailbox"

    init(row: Row) {
        self.init(id: row["id"], accountID: row["account_id"], name: row["name"],
                  kind: ContainerKind(rawValue: row["kind"]) ?? .folders,
                  role: (row["role"] as String?).flatMap(MailboxRole.init(rawValue:)),
                  parentID: row["parent_id"], unreadCount: row["unread_count"], totalCount: row["total_count"])
    }
}

extension MessageRow {
    /// Of the message `m`. The search for newsletters uses it too: the list and the search must agree.
    static let isBulk = "EXISTS (SELECT 1 FROM list_message l WHERE l.message_id = m.id)"

    static let columns = """
        m.id, m.from_json, m.to_json, m.subject, m.preview, m.date, m.is_read, m.is_flagged, m.is_answered,
        m.is_draft, m.has_attachments, COALESCE(m.has_invitation, 0) AS has_invitation, m.thread_id, COALESCE(t.message_count, 1) AS thread_count,
        \(isBulk) AS is_bulk
        """

    init(row: Row) throws {
        self.init(id: row["id"],
                  from: try DatabaseJSON.decode([EmailAddress].self, from: row["from_json"]),
                  to: try DatabaseJSON.decode([EmailAddress].self, from: row["to_json"]),
                  subject: row["subject"], preview: row["preview"], date: Date(databaseMillis: row["date"]),
                  isRead: row["is_read"], isFlagged: row["is_flagged"], isAnswered: row["is_answered"],
                  isDraft: row["is_draft"], hasAttachments: row["has_attachments"], hasInvitation: row["has_invitation"],
                  isBulk: row["is_bulk"], threadID: row["thread_id"], threadMessageCount: row["thread_count"])
    }
}

extension MessageMarks {
    init(row: Row) { self.init(id: row["id"], threadID: row["thread_id"], isRead: row["is_read"], isFlagged: row["is_flagged"]) }
}

extension MessageDetail {
    static func fetch(_ db: Database, id: MessageID, files: URL) throws -> MessageDetail? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT \(MessageRow.columns), m.account_id, m.cc_json, m.size, m.rfc_message_id, m.in_reply_to, m.refs,
                   m.body_state, b.html, b.text, b.raw_path
            FROM message m LEFT JOIN thread t ON t.id = m.thread_id LEFT JOIN body b ON b.message_id = m.id
            WHERE m.id = ?
            """, arguments: [id]) else { return nil }
        let mailboxes = try MailboxID.fetchSet(db, sql: "SELECT mailbox_id FROM message_mailbox WHERE message_id = ?",
                                               arguments: [id])
        let bodyState = BodyState(rawValue: row["body_state"]) ?? .none
        var body: StoredBody?
        if bodyState == .loaded, let rawPath = row["raw_path"] as String? {
            let attachments = try Row.fetchAll(db, sql: "SELECT * FROM attachment WHERE message_id = ? ORDER BY id",
                                               arguments: [id]).map { row in
                StoredAttachment(id: row["id"], partID: row["part_id"], filename: row["filename"], mimeType: row["mime"],
                                 size: row["size"], contentID: row["content_id"], isInline: row["is_inline"],
                                 fileURL: files.appending(path: row["path"] as String))
            }
            body = StoredBody(html: row["html"], text: row["text"], rawURL: files.appending(path: rawPath),
                              attachments: attachments)
        }
        return MessageDetail(row: try MessageRow(row: row), accountID: row["account_id"],
                             cc: try DatabaseJSON.decode([EmailAddress].self, from: row["cc_json"]), size: row["size"],
                             rfcMessageID: row["rfc_message_id"], inReplyTo: row["in_reply_to"],
                             references: try DatabaseJSON.decode([String].self, from: row["refs"]),
                             mailboxIDs: mailboxes, bodyState: bodyState, body: body)
    }
}

extension ActionItem {
    init(row: Row) throws {
        let state = ActionState(rawValue: row["state"]) ?? .queued
        var failure: ActionFailure?
        if state == .failed {
            failure = ActionFailure(code: (row["failure_code"] as String?).flatMap(ActionFailure.Code.init(rawValue:)) ?? .rejected,
                                    message: row["failure_message"] ?? "")
        }
        self.init(id: row["id"], messageID: row["message_id"], messageSubject: row["subject"],
                  action: try DatabaseJSON.decode(MessageAction.self, from: row["mutation_json"]), state: state,
                  attempts: row["attempts"], createdAt: Date(databaseMillis: row["created_at"]), failure: failure)
    }
}

extension Array {
    func chunks(of size: Int) -> [ArraySlice<Element>] {
        stride(from: 0, to: count, by: size).map { self[$0..<Swift.min($0 + size, count)] }
    }
}
