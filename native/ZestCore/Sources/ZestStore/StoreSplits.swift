import Foundation
import GRDB
import ZestCore

// Inbox divided into tabs. Each split is a saved search; what the text of the search means is worked out by the caller, as
// for `searchCandidates`: the database knows nothing about its syntax.

/// A tab over the list of Inbox.
public struct InboxSplit: Identifiable, Hashable, Sendable {
    public var id: SplitID
    public var name: String
    /// In the syntax of the search field.
    public var query: String
    /// An SF Symbol.
    public var icon: String?
    /// An index in the palette of the app.
    public var color: Int?
    /// Its conversations stand in the main tab too.
    public var keepsInMain: Bool
    /// Its new mail is announced as usual.
    public var notifies: Bool
    public init(id: SplitID = SplitID(rawValue: 0), name: String, query: String, icon: String? = nil, color: Int? = nil, keepsInMain: Bool = false,
                notifies: Bool = true) {
        self.id = id; self.name = name; self.query = query; self.icon = icon; self.color = color
        self.keepsInMain = keepsInMain; self.notifies = notifies
    }
}

/// What a query asks for, in the terms of `searchCandidates`.
public struct SearchMatch: Hashable, Sendable {
    /// A ready FTS5 expression; nil: there are no words.
    public var expression: String?
    public var address: SearchAddress?
    public var limits: SearchLimits
    public init(expression: String?, address: SearchAddress? = nil, limits: SearchLimits = SearchLimits()) {
        self.expression = expression; self.address = address; self.limits = limits
    }
}

/// A split with its query worked out.
public struct SplitRule: Hashable, Sendable {
    public var id: SplitID
    /// nil: nothing can match, for example a folder in the query is gone.
    public var match: SearchMatch?
    public var keepsInMain: Bool
    public init(id: SplitID, match: SearchMatch?, keepsInMain: Bool = false) { self.id = id; self.match = match; self.keepsInMain = keepsInMain }
}

/// What is in one tab, as far as the list can show it.
public struct InboxTab: Hashable, Sendable {
    /// Newest first.
    public var messages: [MessageID] = []
    /// Of them.
    public var unread: [MessageID] = []
    public init(messages: [MessageID] = [], unread: [MessageID] = []) { self.messages = messages; self.unread = unread }
}

public struct InboxTabs: Hashable, Sendable {
    /// What no split has taken, and what stays there besides.
    public var main = InboxTab()
    public var splits: [SplitID: InboxTab] = [:]
    public init() {}

    /// The split that has any of these messages.
    public func split(of messages: some Collection<MessageID>) -> SplitID? {
        splits.first { $0.value.messages.contains(where: messages.contains) }?.key
    }
}

extension Store {
    /// From left to right.
    public func splits(of account: AccountID) -> StoreQuery<[InboxSplit]> {
        query { db in
            try Row.fetchAll(db, sql: """
                SELECT id, name, query, icon, color, keeps_in_main, notifies FROM inbox_split WHERE account_id = ? ORDER BY position, id
                """, arguments: [account]).map { row in
                InboxSplit(id: row["id"], name: row["name"], query: row["query"], icon: row["icon"], color: row["color"],
                           keepsInMain: row["keeps_in_main"], notifies: row["notifies"])
            }
        }
    }

    /// Adds the split after the others. Its `id` is ignored.
    @discardableResult
    public func addSplit(_ split: InboxSplit, account: AccountID) async throws -> SplitID {
        try await write { db in
            try db.execute(sql: """
                INSERT INTO inbox_split (account_id, position, name, query, icon, color, keeps_in_main, notifies)
                VALUES (?1, (SELECT COALESCE(MAX(position) + 1, 0) FROM inbox_split WHERE account_id = ?1), ?2, ?3, ?4, ?5, ?6, ?7)
                """, arguments: [account, split.name, split.query, split.icon, split.color, split.keepsInMain, split.notifies])
            return SplitID(rawValue: db.lastInsertedRowID)
        }
    }

    public func updateSplit(_ split: InboxSplit, account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: """
                UPDATE inbox_split SET name = ?, query = ?, icon = ?, color = ?, keeps_in_main = ?, notifies = ? WHERE id = ? AND account_id = ?
                """, arguments: [split.name, split.query, split.icon, split.color, split.keepsInMain, split.notifies, split.id, account])
        }
    }

    public func removeSplit(_ id: SplitID, account: AccountID) async throws {
        try await write { db in try db.execute(sql: "DELETE FROM inbox_split WHERE id = ? AND account_id = ?", arguments: [id, account]) }
    }

    /// Those not named stay after the named ones.
    public func orderSplits(_ ids: [SplitID], account: AccountID) async throws {
        try await write { db in
            let all = try SplitID.fetchAll(db, sql: "SELECT id FROM inbox_split WHERE account_id = ? ORDER BY position, id", arguments: [account])
            let known = Set(all), named = ids.filter(known.contains)
            for (position, id) in (named + all.filter { !named.contains($0) }).enumerated() {
                try db.execute(sql: "UPDATE inbox_split SET position = ? WHERE id = ?", arguments: [position, id])
            }
        }
    }

    // MARK: - What is where

    /// Which tab every message of the list of `mailbox` is in. A conversation goes as a whole to the first rule that any of its
    /// messages there satisfies. What waits in the Screener is in none.
    ///
    /// All of the mailbox is looked through at every change, however long the list on the screen is.
    public func inboxTabs(in mailbox: MailboxID, of account: AccountID, rules: [SplitRule]) -> StoreQuery<InboxTabs> {
        let queries = rules.map { rule in rule.match.map { Self.statement($0, in: account, mailbox: mailbox, normalize: normalizeText) } }
        return query { db in
            let list = try SplitList(db, mailbox)
            // The rule that has each conversation.
            var owner = [Int?](repeating: nil, count: list.conversationCount)
            for (index, statement) in queries.enumerated() {
                guard let statement else { continue }
                for place in try list.places(db, statement) where owner[list.conversations[place]] == nil { owner[list.conversations[place]] = index }
            }
            var tabs = [InboxTab](repeating: InboxTab(), count: rules.count), main = InboxTab()
            for place in list.messages.indices {
                let message = MessageID(rawValue: list.messages[place]), isUnread = list.isUnread[place]
                let index = owner[list.conversations[place]]
                if let index {
                    tabs[index].messages.append(message)
                    if isUnread { tabs[index].unread.append(message) }
                }
                if index.map({ rules[$0].keepsInMain }) ?? true {
                    main.messages.append(message)
                    if isUnread { main.unread.append(message) }
                }
            }
            var result = InboxTabs()
            result.main = main
            for (index, rule) in rules.enumerated() { result.splits[rule.id] = tabs[index] }
            return result
        }
    }

    /// How many conversations of the list of `mailbox` the query finds, whatever other splits there are.
    public func conversationCount(of match: SearchMatch, in mailbox: MailboxID, of account: AccountID) -> StoreQuery<Int> {
        let statement = Self.statement(match, in: account, mailbox: mailbox, normalize: normalizeText)
        return query { db in
            let list = try SplitList(db, mailbox)
            return Set(try list.places(db, statement).map { list.conversations[$0] }).count
        }
    }

    private static func statement(_ match: SearchMatch, in account: AccountID, mailbox: MailboxID, normalize: TextNormalizer) -> SplitStatement {
        let (condition, filter) = condition(in: account, mailbox: mailbox, address: match.address, limits: match.limits, normalize: normalize)
        guard let expression = match.expression else {
            // From the mailbox: it can be much smaller than the account.
            return SplitStatement(sql: "SELECT m.id FROM message_mailbox mm CROSS JOIN message m ON m.id = mm.message_id WHERE mm.mailbox_id = ? AND \(condition)",
                                  arguments: [mailbox] + filter, hasText: match.limits.conditions.contains { if case .text = $0.test { true } else { false } })
        }
        return SplitStatement(sql: "SELECT m.id FROM message_fts CROSS JOIN message m ON m.id = message_fts.rowid WHERE message_fts MATCH ? AND \(condition)",
                              arguments: [expression] + filter, hasText: true)
    }
}

private struct SplitStatement: Sendable {
    var sql: String
    var arguments: StatementArguments
    /// It reads the full-text index.
    var hasText: Bool
}

/// The list of a mailbox reduced to numbers: a conversation is a number too.
private struct SplitList {
    private(set) var messages: [Int64] = []
    private(set) var isUnread: [Bool] = []
    private(set) var conversations: [Int] = []
    private(set) var conversationCount = 0
    private var place: [Int64: Int] = [:]

    init(_ db: Database, _ mailbox: MailboxID) throws {
        let screened = try Store.screened(in: mailbox, db)
        let rows = try Row.fetchCursor(db, sql: """
            SELECT mm.message_id, m.thread_id, mm.is_unread FROM message_mailbox mm CROSS JOIN message m ON m.id = mm.message_id
            WHERE mm.mailbox_id = ?1 AND \(Store.isLoaded("mm.date", in: "?1")) \(screened.condition("mm.message_id"))
            ORDER BY mm.date DESC, mm.message_id DESC
            """, arguments: [mailbox] + screened.arguments)
        var threads: [Int64: Int] = [:]
        while let row = try rows.next() {
            let id: Int64 = row[0], thread: Int64? = row[1]
            place[id] = messages.count
            messages.append(id)
            isUnread.append(row[2])
            if let thread, let known = threads[thread] {
                conversations.append(known)
            } else {
                if let thread { threads[thread] = conversationCount }
                conversations.append(conversationCount)
                conversationCount += 1
            }
        }
    }

    /// Where the messages the statement finds are in the list.
    func places(_ db: Database, _ statement: SplitStatement) throws -> [Int] {
        // The changes of a virtual table are not reported. The index is always written together with these.
        if statement.hasText {
            _ = try Row.fetchOne(db, sql: "SELECT subject, from_json, to_json, cc_json, preview FROM message LIMIT 0")
            _ = try Row.fetchOne(db, sql: "SELECT text, search_text FROM body LIMIT 0")
        }
        var found: [Int] = []
        let ids = try Int64.fetchCursor(db.cachedStatement(sql: statement.sql), arguments: statement.arguments)
        while let id = try ids.next() { if let place = place[id] { found.append(place) } }
        return found
    }
}
