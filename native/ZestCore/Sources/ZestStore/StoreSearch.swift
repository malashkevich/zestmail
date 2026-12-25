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

/// Where to search, and what else must hold for every result: the store checks it exactly, also for what the server found.
public struct SearchLimits: Hashable, Sendable {
    /// The message must be in each of them. With none, Trash and Junk are left out.
    public var mailboxes: [MailboxID]
    public var excludedMailboxes: [MailboxID]
    public var conditions: [SearchCondition]
    /// Whether the server has compared the names of attachments: then its word counts for the messages whose bodies are
    /// not on this Mac, and so whose attachments are unknown here.
    public var trustsServerFilenames: Bool
    public init(mailboxes: [MailboxID] = [], excludedMailboxes: [MailboxID] = [], conditions: [SearchCondition] = [], trustsServerFilenames: Bool = false) {
        self.mailboxes = mailboxes; self.excludedMailboxes = excludedMailboxes; self.conditions = conditions
        self.trustsServerFilenames = trustsServerFilenames
    }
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
    /// - Parameter expression: nil means there are no words, only `limits`: the newest messages that satisfy them.
    /// - Parameter mailbox: nil means the whole account except Trash and Junk. Those are searched only if named
    ///   explicitly, here or in `limits`.
    /// - Parameter including: messages the server found. They become candidates even if the index does not find
    ///   them (the bodies are not in the database yet), but the container and the address are checked for them
    ///   too.
    public func searchCandidates(expression: String?, address: SearchAddress? = nil, weights: SearchWeights = SearchWeights(),
                                 in account: AccountID, mailbox: MailboxID? = nil, limits: SearchLimits = SearchLimits(), including: [MessageID] = [],
                                 ranked: Int = 100, recent: Int = 200) -> StoreQuery<SearchCandidates> {
        let (condition, filter) = Self.condition(in: account, mailbox: mailbox, address: address, limits: limits, including: including, normalize: normalizeText)
        var arguments: StatementArguments = expression.map { [weights.subject, weights.participants, weights.preview, weights.body, $0] } ?? []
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
        let source = expression == nil ? "SELECT m.id, m.date, 0 AS rank FROM message m WHERE 1" : """
            SELECT m.id, m.date, bm25(message_fts, ?, ?, ?, ?) AS rank
            FROM message_fts CROSS JOIN message m ON m.id = message_fts.rowid WHERE message_fts MATCH ?
            """
        let sql = """
            WITH hit AS MATERIALIZED (
                \(source) AND \(condition)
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
        let watchesFiles = limits.conditions.contains { if case .filename = $0.test { true } else { false } }
        let columns = (watchesFiles ? ["body_state"] : []) + ["account_id", "from_json", "to_json", "cc_json", "subject", "preview", "date", "is_read", "is_flagged",
                       "is_answered", "is_draft", "has_attachments", "has_invitation", "thread_id", "rfc_message_id", "detached_at"]
        var regions: [any DatabaseRegionConvertible & Sendable] = [
            Table("message").select(columns.map { Column($0) }),
            Table("body").select(Column("text"), Column("search_text")),
            Table("thread").select(Column("message_count")),
            Table("message_mailbox").select(Column("message_id"), Column("mailbox_id")),
            Table("mailbox").select(Column("role")),
        ]
        if watchesFiles { regions.append(Table("attachment")) }
        if limits.conditions.contains(where: \.isLocal) { regions += [Table("list_message"), Table("inbox_vip")] as [any DatabaseRegionConvertible & Sendable] }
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

    /// Everything a message `m` must satisfy besides the words. One for the search and the splits of Inbox: a query means the
    /// same in both.
    static func condition(in account: AccountID, mailbox: MailboxID?, address: SearchAddress?, limits: SearchLimits, including: [MessageID] = [],
                          normalize: TextNormalizer) -> (String, StatementArguments) {
        var condition = "m.account_id = ? AND m.detached_at IS NULL"
        var filter: StatementArguments = [account]
        let places = [mailbox].compactMap { $0 } + limits.mailboxes
        for place in places {
            condition += " AND EXISTS (SELECT 1 FROM message_mailbox WHERE message_id = m.id AND mailbox_id = ?)"
            filter += [place]
        }
        for place in limits.excludedMailboxes {
            condition += " AND NOT EXISTS (SELECT 1 FROM message_mailbox WHERE message_id = m.id AND mailbox_id = ?)"
            filter += [place]
        }
        if places.isEmpty {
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
        for item in limits.conditions {
            guard let (sql, values) = Self.sql(item, trusting: limits.trustsServerFilenames ? including : [], normalize: normalize) else { continue }
            condition += " AND \(item.isNegated ? "NOT " : "")(\(sql))"
            filter += values
        }
        return (condition, filter)
    }

    /// The condition without its negation; nil if there is nothing to check.
    private static func sql(_ condition: SearchCondition, trusting found: [MessageID], normalize: TextNormalizer) -> (String, StatementArguments)? {
        func matches(_ column: String) -> String { "\(TextMatch.name)(\(column), ?)" }
        switch condition.test {
        case let .person(names, role):
            let fields: [SearchAddress.Field] = switch role {
            case .with: SearchAddress.Field.allCases
            case .from: [.from]
            case .to: [.to]
            case .cc: [.cc]
            }
            let words = names.map { TextMatch.words($0, normalize) }.filter { !$0.isEmpty }
            guard !words.isEmpty else { return nil }
            var arguments = StatementArguments()
            let parts = fields.flatMap { field in
                words.map { word in
                    arguments += [word, word]
                    return "EXISTS (SELECT 1 FROM json_each(m.\(field.rawValue)) WHERE \(matches("json_extract(value, '$.name')")) OR \(matches("json_extract(value, '$.email')")))"
                }
            }
            return (parts.joined(separator: " OR "), arguments)
        case .subject(let text):
            let words = TextMatch.words(text, normalize)
            return words.isEmpty ? nil : (matches("m.subject"), [words])
        case .text(let text):
            let words = TextMatch.words(text, normalize)
            // Letters, digits and spaces only: nothing in it can be the index's syntax.
            return words.isEmpty ? nil : ("m.id IN (SELECT rowid FROM message_fts WHERE message_fts MATCH ?)", ["\"\(words)\"*"])
        case .filename(let text):
            let words = TextMatch.words(text, normalize)
            guard !words.isEmpty else { return nil }
            let known = "EXISTS (SELECT 1 FROM attachment f WHERE f.message_id = m.id AND f.is_inline = 0 AND \(matches("f.filename")))"
            guard !condition.isNegated, !found.isEmpty else { return (known, [words]) }
            return ("\(known) OR (m.body_state <> 'loaded' AND m.id IN (\(databaseQuestionMarks(count: found.count))))", [words] + StatementArguments(found))
        case .hasAttachment: return ("m.has_attachments = 1", [])
        case .isUnread: return ("m.is_read = 0", [])
        case .isFlagged: return ("m.is_flagged = 1", [])
        case .local(.invitation): return ("m.has_invitation = 1", [])
        case .local(.mailingList): return ("EXISTS (SELECT 1 FROM list_message l WHERE l.message_id = m.id)", [])
        case .local(.vip): return ("m.sender_key IS NOT NULL AND EXISTS (SELECT 1 FROM inbox_vip v WHERE v.account_id = m.account_id AND v.email = m.sender_key)", [])
        case let .date(from, until):
            let parts = [from.map { _ in "m.date >= ?" }, until.map { _ in "m.date < ?" }].compactMap { $0 }
            return parts.isEmpty ? nil : (parts.joined(separator: " AND "), StatementArguments([from, until].compactMap { $0?.databaseMillis }))
        }
    }
}

/// The exact check of a piece of text, see `SearchCondition`. The full-text index cannot do it for one address of many or
/// for the name of a file.
enum TextMatch {
    static let name = "zest_matches"

    static func function(_ normalize: @escaping Store.TextNormalizer) -> DatabaseFunction {
        DatabaseFunction(name, argumentCount: 2, pure: true) { values in
            guard let text = String.fromDatabaseValue(values[0]), let words = String.fromDatabaseValue(values[1]) else { return false }
            return matches(text, words, normalize)
        }
    }

    static func matches(_ text: String, _ words: String, _ normalize: Store.TextNormalizer) -> Bool {
        // Chinese and Japanese have no spaces: a word can be in the middle of what looks like one.
        let isUnspaced = words.unicodeScalars.contains { $0.value >= 0x2E80 }
        return (" " + self.words(text, normalize)).contains(isUnspaced ? words : " " + words)
    }

    /// Letters and digits in the form of the index, with single spaces between the words.
    static func words(_ text: String, _ normalize: Store.TextNormalizer) -> String {
        var result = String.UnicodeScalarView(), isGap = false
        for scalar in normalize(text).unicodeScalars {
            let isWord = scalar.isASCII ? CharacterSet.alphanumerics.contains(scalar) : scalar.properties.isAlphabetic || scalar.properties.numericType != nil
            if isWord {
                if isGap, !result.isEmpty { result.append(" ") }
                result.append(scalar)
                isGap = false
            } else {
                isGap = true
            }
        }
        return String(result)
    }
}
