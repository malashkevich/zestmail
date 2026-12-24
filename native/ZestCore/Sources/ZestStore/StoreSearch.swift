import Foundation
import GRDB
import ZestCore

// Candidate selection for search. The database knows nothing about query parsing or the final order: the caller
// supplies the ready expression and weights (ZestSearch in the app).

/// Weights of the index columns for `bm25()`.
public struct SearchWeights: Hashable, Sendable {
    public var subject: Double
    public var participants: Double
    public var preview: Double
    public var body: Double
    public init(subject: Double = 1, participants: Double = 1, preview: Double = 1, body: Double = 1) {
        self.subject = subject; self.participants = participants; self.preview = preview; self.body = body
    }
}

/// An address that must be in one of the message's fields. FTS5 finds an address only approximately (inside a
/// longer one or in another role), and filtering after `LIMIT` would lose matching messages.
public struct SearchAddress: Hashable, Sendable {
    public enum Field: String, Sendable, CaseIterable {
        case from = "from_json", to = "to_json", cc = "cc_json"
    }
    public var email: String
    public var fields: Set<Field>
    public init(email: String, fields: Set<Field> = Set(Field.allCases)) { self.email = email; self.fields = fields }
}

/// A message found by the index and everything needed for the exact check and ranking.
public struct SearchCandidate: Identifiable, Hashable, Sendable {
    public var row: MessageRow
    public var cc: [EmailAddress]
    public var rfcMessageID: String?
    /// `bm25()`: the smaller, the better the match.
    public var rank: Double
    public var id: MessageID { row.id }
}

public struct SearchCandidates: Hashable, Sendable {
    /// Newest first.
    public var messages: [SearchCandidate]
    /// Labels or folders: how copies of one message are recognized depends on this.
    public var containers: ContainerKind
}

extension Store {
    /// Candidates for a ready FTS5 MATCH expression: the best `ranked` by bm25 together with the newest
    /// `recent`.
    ///
    /// bm25 alone is not enough: for a broad query it would return random old messages and the recent ones
    /// would be lost. The words in the expression must already be processed by `normalizeText`. A wrong
    /// expression is a read error.
    ///
    /// - Parameter mailbox: nil means the whole account except Trash and Junk. Those are searched only if named
    ///   explicitly.
    /// - Parameter including: messages the server found. They become candidates even if the index does not find
    ///   them (the bodies are not in the database yet), but the container and the address are checked for them
    ///   too.
    public func searchCandidates(expression: String, address: SearchAddress? = nil, weights: SearchWeights = SearchWeights(),
                                 in account: AccountID, mailbox: MailboxID? = nil, including: [MessageID] = [],
                                 ranked: Int = 100, recent: Int = 200) -> StoreQuery<SearchCandidates> {
        var condition = "m.account_id = ? AND m.detached_at IS NULL"
        var filter: StatementArguments = [account]
        if let mailbox {
            condition += " AND EXISTS (SELECT 1 FROM message_mailbox WHERE message_id = m.id AND mailbox_id = ?)"
            filter += [mailbox]
        } else {
            // A list, not a subquery per message: there are few messages in Trash and Junk, but tens of
            // thousands of candidates.
            condition += """
                 AND m.id NOT IN (SELECT mm.message_id FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id
                                  WHERE b.account_id = ? AND b.role IN ('trash', 'junk'))
                """
            filter += [account]
        }
        // lower() in SQLite knows only ASCII; the caller will check an address with other letters.
        if let address, !address.fields.isEmpty, address.email.utf8.allSatisfy({ $0 < 0x80 }) {
            let key = address.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let fields = SearchAddress.Field.allCases.filter(address.fields.contains)
            condition += " AND (" + fields.map {
                "EXISTS (SELECT 1 FROM json_each(m.\($0.rawValue)) WHERE lower(trim(json_extract(value, '$.email'))) = ?)"
            }.joined(separator: " OR ") + ")"
            for _ in fields { filter += [key] }
        }
        var arguments: StatementArguments = [weights.subject, weights.participants, weights.preview, weights.body, expression]
        arguments += filter
        arguments += [ranked, recent]
        var extra = ""
        if !including.isEmpty {
            // Rank 0 is worse than any match: bm25 ones are negative.
            extra = """
                UNION
                SELECT m.id, 0 FROM message m WHERE m.id IN (\(databaseQuestionMarks(count: including.count)))
                    AND m.id NOT IN (SELECT id FROM hit) AND \(condition)
                """
            arguments += StatementArguments(including)
            arguments += filter
        }
        let sql = """
            WITH hit AS MATERIALIZED (
                SELECT m.id, m.date, bm25(message_fts, ?, ?, ?, ?) AS rank
                FROM message_fts CROSS JOIN message m ON m.id = message_fts.rowid
                WHERE message_fts MATCH ? AND \(condition)
            ), chosen AS (
                SELECT * FROM (SELECT id, rank FROM hit ORDER BY rank, date DESC, id DESC LIMIT ?)
                UNION
                SELECT * FROM (SELECT id, rank FROM hit ORDER BY date DESC, id DESC LIMIT ?)
                \(extra)
            )
            SELECT \(MessageRow.columns), m.cc_json, m.rfc_message_id, c.rank FROM chosen c
            JOIN message m ON m.id = c.id LEFT JOIN thread t ON t.id = m.thread_id
            ORDER BY m.date DESC, m.id DESC
            """
        // SQLite does not report changes of a virtual table, but the index is always written in one transaction
        // with message (the header) or body (the text).
        let columns = ["account_id", "from_json", "to_json", "cc_json", "subject", "preview", "date", "is_read", "is_flagged",
                       "is_answered", "is_draft", "has_attachments", "has_invitation", "thread_id", "rfc_message_id", "detached_at"]
        let regions: [any DatabaseRegionConvertible & Sendable] = [
            Table("message").select(columns.map { Column($0) }),
            Table("body").select(Column("text"), Column("search_text")),
            Table("thread").select(Column("message_count")),
            Table("message_mailbox").select(Column("message_id"), Column("mailbox_id")),
            Table("mailbox").select(Column("role")),
        ]
        return StoreQuery(reader: writer, regions: regions) { [arguments] db in
            let kind = try String.fetchOne(db, sql: "SELECT container_kind FROM account WHERE id = ?", arguments: [account])
            let messages = try Row.fetchAll(db.cachedStatement(sql: sql), arguments: arguments).map { row in
                SearchCandidate(row: try MessageRow(row: row),
                                cc: try DatabaseJSON.decode([EmailAddress].self, from: row["cc_json"]),
                                rfcMessageID: row["rfc_message_id"], rank: row["rank"])
            }
            return SearchCandidates(messages: messages, containers: kind.flatMap(ContainerKind.init(rawValue:)) ?? .folders)
        }
    }
}
