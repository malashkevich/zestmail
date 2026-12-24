import Foundation
import GRDB
import ZestCore

// The policy for arriving mail: blocked senders, muted conversations, the Screener, notifications by sender.
//
// It is applied in the transaction that writes messages the database did not have (`MailTransaction.applyPolicy`), so
// what it takes out of Inbox is never seen there, and it is expressed as ordinary queued actions: the server gets them like
// the user's own, when there is a network. The rules live on this Mac and work while the app is running. Only messages that
// came after a decision are affected, once each: what somebody has moved back to Inbox stays there.
//
// The Screener moves nothing. A message held by it stays in Inbox on the server and is only left out of the queries here, so
// other devices do not notice it, and turning it off shows everything at once.

/// What the user has decided about one sender or domain.
public struct SenderRule: Identifiable, Hashable, Sendable {
    public var key: SenderKey
    /// nil: only notifications are set.
    public var decision: SenderDecision?
    public var decidedAt: Date?
    public var notification: SenderNotification?
    /// The server blocks the sender too, also when this Mac is off.
    public var isOnServer: Bool
    public var id: SenderKey { key }
}

public struct MailPolicy: Hashable, Sendable {
    /// Alphabetically.
    public var rules: [SenderRule]
    public var blockedPlace: BlockedMailPlace
    public var blocksOnServer: Bool
    /// When the Screener was turned on. nil: it is off.
    public var screeningSince: Date?

    public init(rules: [SenderRule] = [], blockedPlace: BlockedMailPlace = .trash, blocksOnServer: Bool = true, screeningSince: Date? = nil) {
        self.rules = rules; self.blockedPlace = blockedPlace; self.blocksOnServer = blocksOnServer; self.screeningSince = screeningSince
    }

    public var isScreening: Bool { screeningSince != nil }
    public var decisions: SenderDecisions<SenderDecision> {
        .init(Dictionary(uniqueKeysWithValues: rules.compactMap { rule in rule.decision.map { (rule.key, $0) } }))
    }
    public var notifications: SenderDecisions<SenderNotification> {
        .init(Dictionary(uniqueKeysWithValues: rules.compactMap { rule in rule.notification.map { (rule.key, $0) } }))
    }
    public func rule(_ key: SenderKey) -> SenderRule? { rules.first { $0.key == key } }
}

/// Somebody new, whose messages wait for a decision.
public struct ScreenedSender: Identifiable, Hashable, Sendable {
    /// The address in lowercase.
    public var id: String
    /// The newest message.
    public var latest: MessageRow
    /// All that wait, newest first.
    public var messages: [MessageID]
    public var unreadCount: Int
    /// Known only when the body of the newest message is loaded.
    public var unsubscribe: MessageUnsubscribe?

    public var sender: EmailAddress { latest.from.first ?? EmailAddress(email: id) }
}

/// How the policy was before a change of it.
package enum PolicyChange: Hashable, Sendable {
    /// nil: there was no rule.
    case sender(SenderKey, before: StoredSenderRule?)
    /// The keys that were not there.
    case muted([String])
}

package struct StoredSenderRule: Hashable, Sendable {
    var decision: String?
    var decidedAt: Int64?
    var notify: String?
}

// MARK: - For the interface

extension Store {
    public func mailPolicy(of account: AccountID) -> StoreQuery<MailPolicy> {
        query { db in try Self.policy(of: account, in: db) }
    }

    /// New mail in these conversations is archived.
    public func mutedThreads(of account: AccountID) -> StoreQuery<Set<ThreadID>> {
        query { db in try Set(Self.mutedThreads(of: account, in: db).keys) }
    }

    /// Who waits in the Screener, newest first. Empty while it is off.
    public func screenedSenders(of account: AccountID) -> StoreQuery<[ScreenedSender]> {
        query { db in
            guard let inbox = try Self.inbox(of: account, in: db) else { return [] }
            let screened = try Self.screened(in: inbox, db)
            guard !screened.senders.isEmpty else { return [] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(MessageRow.columns), m.sender_key FROM message m JOIN message_mailbox mm ON mm.message_id = m.id AND mm.mailbox_id = ?
                LEFT JOIN thread t ON t.id = m.thread_id
                WHERE m.date >= ? AND m.sender_key IN (SELECT value FROM json_each(?)) ORDER BY m.date DESC, m.id DESC
                """, arguments: [inbox, screened.since, screened.json])
            var found: [ScreenedSender] = [], positions: [String: Int] = [:]
            for row in rows {
                let sender: String = row["sender_key"], message = try MessageRow(row: row)
                if let position = positions[sender] {
                    found[position].messages.append(message.id)
                    found[position].unreadCount += message.isRead ? 0 : 1
                } else {
                    positions[sender] = found.count
                    found.append(ScreenedSender(id: sender, latest: message, messages: [message.id], unreadCount: message.isRead ? 0 : 1,
                                                unsubscribe: try Self.unsubscribe(of: message.id, in: db)))
                }
            }
            return found
        }
    }

    /// Messages in Inbox from any of these senders, also those the list has not been scrolled to.
    public func inboxMessages(from keys: [SenderKey], account: AccountID) -> StoreQuery<[MessageID]> {
        query { db in try Self.inboxMessages(of: account, in: db) { sender in keys.contains { $0.covers(sender) } } }
    }

    /// Turning the Screener on concerns only senders whose first mail comes later: everybody who has written before is let
    /// through, and nothing that is in Inbox now leaves it.
    public func setScreening(_ isOn: Bool, account: AccountID) async throws {
        try await write { db in
            let since: Int64? = try Int64.fetchOne(db, sql: "SELECT screening_since FROM mail_policy WHERE account_id = ?", arguments: [account])
            guard isOn != (since != nil) else { return }
            if isOn {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO known_sender (account_id, email)
                    SELECT DISTINCT account_id, sender_key FROM message WHERE account_id = ? AND sender_key <> ''
                    """, arguments: [account])
            }
            try Self.updatePolicy(account, "screening_since", isOn ? Date().databaseMillis : nil, in: db)
        }
    }

    public func setBlockedPlace(_ place: BlockedMailPlace, account: AccountID) async throws {
        try await write { db in try Self.updatePolicy(account, "blocked_place", place.rawValue, in: db) }
    }

    /// Whether senders are blocked on the server too. Nothing changes for a server that cannot do it.
    public func setBlocksOnServer(_ value: Bool, account: AccountID) async throws {
        try await write { db in try Self.updatePolicy(account, "blocks_on_server", value, in: db) }
    }

    /// - Parameter notification: nil: as the settings say.
    public func setNotification(_ notification: SenderNotification?, for keys: [SenderKey], account: AccountID) async throws {
        try await write { db in
            for key in keys {
                var rule = try Self.rule(key, account, in: db) ?? StoredSenderRule()
                rule.notify = notification?.rawValue
                try Self.save(rule, for: key, account, in: db)
            }
        }
    }

    private static func updatePolicy(_ account: AccountID, _ column: String, _ value: (any DatabaseValueConvertible)?, in db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO mail_policy (account_id) VALUES (?)", arguments: [account])
        try db.execute(sql: "UPDATE mail_policy SET \(column) = ? WHERE account_id = ?", arguments: [value, account])
    }
}

// MARK: - For the engine

extension Store {
    /// Remembers a decision; nil forgets it.
    /// - Parameter cleaning: what is in Inbox from the blocked senders now goes where their new mail will go.
    package func decide(_ decision: SenderDecision?, about keys: [SenderKey], cleaning: Bool,
                        account: AccountID) async throws -> (changes: [MessageChange], policy: [PolicyChange]) {
        try await mailWrite(account) { mail in
            var policy: [PolicyChange] = []
            for key in keys {
                let before = try Self.rule(key, account, in: mail.db)
                guard before?.decision != decision?.rawValue else { continue }
                var rule = before ?? StoredSenderRule()
                rule.decision = decision?.rawValue
                rule.decidedAt = decision == nil ? nil : mail.now
                try Self.save(rule, for: key, account, in: mail.db)
                policy.append(.sender(key, before: before))
            }
            var changes: [MessageChange] = []
            if cleaning, decision == .blocked, let action = mail.blockingAction(try Self.policy(of: account, in: mail.db).blockedPlace) {
                // An allowed address of a blocked domain keeps its mail.
                let decisions = try Self.policy(of: account, in: mail.db).decisions
                for id in try Self.inboxMessages(of: account, in: mail.db, where: { sender in
                    keys.contains { $0.covers(sender) } && decisions(sender)?.value == .blocked
                }) {
                    if let change = try mail.enqueue(action, on: id).change { changes.append(change) }
                }
            }
            return (changes, policy)
        }
    }

    /// Mutes the conversations of these messages and takes them out of Inbox, if the account has somewhere to archive to.
    package func mute(_ messages: [MessageID], account: AccountID) async throws -> (changes: [MessageChange], policy: [PolicyChange]) {
        try await mailWrite(account) { mail in
            let muted = try Self.mutedThreads(of: account, in: mail.db)
            var changes: [MessageChange] = [], added: [String] = []
            for thread in try Self.threads(of: messages, account, in: mail.db) {
                if muted[thread] == nil {
                    for key in try Self.muteKeys(of: thread, account, in: mail.db) {
                        try mail.db.execute(sql: "INSERT OR IGNORE INTO muted_conversation (account_id, key, muted_at) VALUES (?, ?, ?)",
                                            arguments: [account, key, mail.now])
                        if mail.db.changesCount == 1 { added.append(key) }
                    }
                }
                guard mail.canArchive, let inbox = mail.rules.roles[.inbox] else { continue }
                for id in try MessageID.fetchAll(mail.db, sql: """
                    SELECT m.id FROM message m JOIN message_mailbox mm ON mm.message_id = m.id AND mm.mailbox_id = ? WHERE m.thread_id = ?
                    """, arguments: [inbox, thread]) {
                    if let change = try mail.enqueue(.archive, on: id).change { changes.append(change) }
                }
            }
            return (changes, added.isEmpty ? [] : [.muted(added)])
        }
    }

    package func unmute(_ messages: [MessageID], account: AccountID) async throws {
        try await write { db in
            for thread in try Self.threads(of: messages, account, in: db) { try Self.unmute(thread, account, in: db) }
        }
    }

    /// Undoes changes of the policy together with the moves they caused.
    package func undo(_ changes: [MessageChange], policy: [PolicyChange], account: AccountID) async throws {
        try await write { db in
            for change in policy.reversed() {
                switch change {
                case let .sender(key, before): try Self.save(before ?? StoredSenderRule(), for: key, account, in: db)
                case let .muted(keys):
                    for key in keys {
                        try db.execute(sql: "DELETE FROM muted_conversation WHERE account_id = ? AND key = ?", arguments: [account, key])
                    }
                }
            }
        }
        try await undo(changes, account: account)
    }

    // MARK: Filters on the server

    package struct FilterWork: Sendable, Equatable {
        package var missing: [SenderKey] = []
        package var stale: [(key: SenderKey, id: RemoteFilterID)] = []
        package var place = BlockedMailPlace.trash
        package static func == (a: Self, b: Self) -> Bool {
            a.missing == b.missing && a.place == b.place && a.stale.map(\.key) == b.stale.map(\.key) && a.stale.map(\.id) == b.stale.map(\.id)
        }
    }

    /// How the filters on the server differ from the blocked senders.
    package func filterWork(of account: AccountID) -> StoreQuery<FilterWork> {
        query { db in
            let policy = try Self.policy(of: account, in: db)
            let blocked = policy.blocksOnServer ? policy.rules.filter { $0.decision == .blocked }.map(\.key) : []
            var work = FilterWork(place: policy.blockedPlace), kept: Set<SenderKey> = []
            for row in try Row.fetchAll(db, sql: "SELECT key, place, remote_id FROM sender_filter WHERE account_id = ? ORDER BY key", arguments: [account]) {
                guard let key = SenderKey(rawValue: row["key"]) else { continue }
                if blocked.contains(key), row["place"] == policy.blockedPlace.rawValue { kept.insert(key) } else {
                    work.stale.append((key, RemoteFilterID(row["remote_id"] as String)))
                }
            }
            work.missing = blocked.filter { !kept.contains($0) }
            return work
        }
    }

    package func saveFilter(_ id: RemoteFilterID, for key: SenderKey, place: BlockedMailPlace, account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: """
                INSERT INTO sender_filter (account_id, key, place, remote_id) VALUES (?, ?, ?, ?)
                ON CONFLICT (account_id, key) DO UPDATE SET place = excluded.place, remote_id = excluded.remote_id
                """, arguments: [account, key.rawValue, place.rawValue, id.rawValue])
        }
    }

    package func forgetFilter(_ id: RemoteFilterID, account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "DELETE FROM sender_filter WHERE account_id = ? AND remote_id = ?", arguments: [account, id.rawValue])
        }
    }
}

// MARK: - Inside a transaction

extension Store {
    /// Identifies a message in `policy_log` for the row `m`. Several messages can share a Message-ID, so that alone is not enough.
    static let policyKey = "(COALESCE(m.rfc_message_id, '') || '|' || COALESCE(m.sender_key, '') || '|' || m.date)"

    static func policy(of account: AccountID, in db: Database) throws -> MailPolicy {
        var policy = MailPolicy()
        if let row = try Row.fetchOne(db, sql: "SELECT blocked_place, blocks_on_server, screening_since FROM mail_policy WHERE account_id = ?",
                                      arguments: [account]) {
            policy.blockedPlace = BlockedMailPlace(rawValue: row["blocked_place"]) ?? .trash
            policy.blocksOnServer = row["blocks_on_server"]
            policy.screeningSince = (row["screening_since"] as Int64?).map(Date.init(databaseMillis:))
        }
        policy.rules = try Row.fetchAll(db, sql: """
            SELECT r.key, r.decision, r.decided_at, r.notify, f.id IS NOT NULL AS on_server FROM sender_rule r
            LEFT JOIN sender_filter f ON f.account_id = r.account_id AND f.key = r.key WHERE r.account_id = ? ORDER BY r.key
            """, arguments: [account]).compactMap { row in
            SenderKey(rawValue: row["key"]).map { key in
                SenderRule(key: key, decision: (row["decision"] as String?).flatMap(SenderDecision.init),
                           decidedAt: (row["decided_at"] as Int64?).map(Date.init(databaseMillis:)),
                           notification: (row["notify"] as String?).flatMap(SenderNotification.init), isOnServer: row["on_server"])
            }
        }
        return policy
    }

    private static func rule(_ key: SenderKey, _ account: AccountID, in db: Database) throws -> StoredSenderRule? {
        try Row.fetchOne(db, sql: "SELECT decision, decided_at, notify FROM sender_rule WHERE account_id = ? AND key = ?",
                         arguments: [account, key.rawValue])
            .map { StoredSenderRule(decision: $0["decision"], decidedAt: $0["decided_at"], notify: $0["notify"]) }
    }

    /// A rule that says nothing is deleted.
    private static func save(_ rule: StoredSenderRule, for key: SenderKey, _ account: AccountID, in db: Database) throws {
        guard rule.decision != nil || rule.notify != nil else {
            return try db.execute(sql: "DELETE FROM sender_rule WHERE account_id = ? AND key = ?", arguments: [account, key.rawValue])
        }
        try db.execute(sql: """
            INSERT INTO sender_rule (account_id, key, decision, decided_at, notify) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT (account_id, key) DO UPDATE SET decision = excluded.decision, decided_at = excluded.decided_at, notify = excluded.notify
            """, arguments: [account, key.rawValue, rule.decision, rule.decidedAt, rule.notify])
    }

    static func inbox(of account: AccountID, in db: Database) throws -> MailboxID? {
        try MailboxID.fetchOne(db, sql: "SELECT id FROM mailbox WHERE account_id = ? AND role = 'inbox' ORDER BY position LIMIT 1", arguments: [account])
    }

    private static func inboxMessages(of account: AccountID, in db: Database, where isWanted: (String) -> Bool) throws -> [MessageID] {
        guard let inbox = try inbox(of: account, in: db) else { return [] }
        return try Row.fetchAll(db, sql: """
            SELECT m.id, m.sender_key FROM message_mailbox mm JOIN message m ON m.id = mm.message_id
            WHERE mm.mailbox_id = ? AND m.sender_key IS NOT NULL ORDER BY mm.date DESC, m.id DESC
            """, arguments: [inbox]).filter { isWanted($0["sender_key"]) }.map { $0["id"] }
    }

    // MARK: Muted conversations

    /// And since when.
    static func mutedThreads(of account: AccountID, in db: Database) throws -> [ThreadID: Int64] {
        var found: [ThreadID: Int64] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT t.id, k.muted_at FROM muted_conversation k JOIN thread t ON t.account_id = k.account_id AND t.remote_id = substr(k.key, 8)
            WHERE k.account_id = ?1 AND k.key LIKE 'thread:%'
            UNION ALL SELECT r.thread_id, k.muted_at FROM muted_conversation k
            JOIN thread_reference r ON r.account_id = k.account_id AND r.rfc_id = substr(k.key, 5)
            WHERE k.account_id = ?1 AND k.key LIKE 'rfc:%'
            UNION ALL SELECT t.id, k.muted_at FROM muted_conversation k
            JOIN thread t ON t.account_id = k.account_id AND t.id = CAST(substr(k.key, 7) AS INTEGER)
            WHERE k.account_id = ?1 AND k.key LIKE 'local:%'
            """, arguments: [account]) {
            let thread: ThreadID = row["id"], at: Int64 = row["muted_at"]
            found[thread] = min(found[thread] ?? at, at)
        }
        return found
    }

    private static func muteKeys(of thread: ThreadID, _ account: AccountID, in db: Database) throws -> [String] {
        if let remote = try String.fetchOne(db, sql: "SELECT remote_id FROM thread WHERE id = ?", arguments: [thread]) { return ["thread:" + remote] }
        return ["local:\(thread.rawValue)"] + (try String.fetchAll(db, sql: "SELECT rfc_id FROM thread_reference WHERE account_id = ? AND thread_id = ?",
                                                                   arguments: [account, thread])).map { "rfc:" + $0 }
    }

    static func unmute(_ thread: ThreadID, _ account: AccountID, in db: Database) throws {
        for key in try muteKeys(of: thread, account, in: db) {
            try db.execute(sql: "DELETE FROM muted_conversation WHERE account_id = ? AND key = ?", arguments: [account, key])
        }
    }

    private static func threads(of messages: [MessageID], _ account: AccountID, in db: Database) throws -> [ThreadID] {
        var found: [ThreadID] = []
        for id in messages {
            guard let thread = try ThreadID.fetchOne(db, sql: "SELECT thread_id FROM message WHERE id = ? AND account_id = ? AND thread_id IS NOT NULL",
                                                     arguments: [id, account]), !found.contains(thread) else { continue }
            found.append(thread)
        }
        return found
    }

    // MARK: The Screener

    /// The senders a list has to leave out.
    struct Screened {
        var account = AccountID(rawValue: 0)
        var since: Int64 = 0
        var senders: Set<String> = []

        var json: String { (try? DatabaseJSON.encode(senders.sorted())) ?? "[]" }
        /// Starts with AND. Empty if there is nobody.
        func condition(_ id: String) -> String {
            senders.isEmpty ? "" : """
                 AND \(id) NOT IN (SELECT x.id FROM message x WHERE x.account_id = \(account.rawValue) AND x.date >= \(since)
                     AND x.sender_key IN (SELECT value FROM json_each(?)))
                """
        }
        var arguments: StatementArguments { senders.isEmpty ? [] : [json] }
    }

    /// Nobody if the mailbox is not Inbox or the Screener is off.
    static func screened(in mailbox: MailboxID, _ db: Database) throws -> Screened {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT p.account_id, p.screening_since FROM mailbox b JOIN mail_policy p ON p.account_id = b.account_id
            WHERE b.id = ? AND b.role = 'inbox' AND p.screening_since IS NOT NULL
            """, arguments: [mailbox]) else { return Screened() }
        let account: AccountID = row["account_id"], since: Int64 = row["screening_since"]
        let candidates = try String.fetchSet(db, sql: """
            SELECT DISTINCT m.sender_key FROM message m JOIN message_mailbox mm ON mm.message_id = m.id
            WHERE mm.mailbox_id = ? AND mm.date >= ? AND m.is_draft = 0 AND m.sender_key IS NOT NULL
            """, arguments: [mailbox, since])
        guard !candidates.isEmpty else { return Screened() }
        func addresses(_ sql: String) throws -> Set<String> { try String.fetchSet(db, sql: sql, arguments: [account]) }
        let rules = ScreeningRules(
            since: Date(databaseMillis: since),
            own: try aliases(of: account, in: db).union(addresses("SELECT lower(trim(email)) FROM account WHERE id = ?")),
            known: try addresses("SELECT email FROM known_sender WHERE account_id = ?"),
            writtenTo: try addresses("SELECT email FROM written_to WHERE account_id = ?"),
            contacts: try savedAddresses(in: db),
            vips: try addresses("SELECT email FROM inbox_vip WHERE account_id = ?"),
            decisions: try policy(of: account, in: db).decisions)
        return Screened(account: account, since: since, senders: candidates.filter { rules.holds($0, date: rules.since) })
    }

    /// Unread messages in Inbox that the user does not see there.
    static func screenedUnread(_ db: Database) throws -> [AccountID: Int] {
        var counts: [AccountID: Int] = [:]
        for account in try AccountID.fetchAll(db, sql: "SELECT account_id FROM mail_policy WHERE screening_since IS NOT NULL") {
            guard let inbox = try inbox(of: account, in: db) else { continue }
            let screened = try screened(in: inbox, db)
            guard !screened.senders.isEmpty else { continue }
            counts[account] = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM message m JOIN message_mailbox mm ON mm.message_id = m.id AND mm.mailbox_id = ?
                WHERE mm.is_unread = 1 AND m.date >= ? AND m.sender_key IN (SELECT value FROM json_each(?))
                """, arguments: [inbox, screened.since, screened.json])
        }
        return counts
    }
}

// MARK: - Arriving mail

extension MailTransaction {
    /// For how long to remember what the policy has done.
    private static let logAge: Int64 = 180 * 24 * 3600 * 1000

    var canArchive: Bool { rules.kind == .labels || rules.roles[.archive] != nil }

    /// nil: the account has neither Trash nor Junk.
    func blockingAction(_ place: BlockedMailPlace) -> MessageAction? {
        let junk = rules.roles[.junk].map { MessageAction.move(to: $0) }, trash = rules.roles[.trash].map { _ in MessageAction.trash }
        return switch place {
        case .trash: trash ?? junk
        case .junk: junk ?? trash
        }
    }

    /// - Parameter ids: messages the database did not have before.
    mutating func applyPolicy(to ids: [MessageID]) throws {
        guard !ids.isEmpty else { return }
        let policy = try Store.policy(of: account, in: db), since = policy.screeningSince?.databaseMillis
        var muted = try Store.mutedThreads(of: account, in: db)
        guard !policy.rules.isEmpty || since != nil || !muted.isEmpty else { return }
        let decisions = policy.decisions, tolerance = Int64(Store.newMailTolerance * 1000)
        let own = try Store.aliases(of: account, in: db).union(String.fetchAll(db, sql: "SELECT lower(trim(email)) FROM account WHERE id = ?", arguments: [account]))
        var messages: [Row] = []
        for chunk in ids.chunks(of: 500) {
            // A twin is the same message moved here from another folder.
            messages += try Row.fetchAll(db, sql: """
                SELECT m.id, m.thread_id, m.date, m.sender_key, m.from_json, m.to_json, m.cc_json, \(Store.policyKey) AS policy_key,
                    EXISTS(SELECT 1 FROM policy_log p WHERE p.account_id = m.account_id AND p.message_key = \(Store.policyKey)) AS is_done
                FROM message m WHERE m.is_draft = 0 AND m.twin_of IS NULL AND m.detached_at IS NULL AND m.sender_key IS NOT NULL
                    AND m.id IN (\(databaseQuestionMarks(count: chunk.count)))
                """, arguments: StatementArguments(chunk))
        }
        let settled = Set([MailboxRole.trash, .junk, .sent, .drafts].compactMap { rules.roles[$0] })
        for row in messages.sorted(by: { ($0["date"] as Int64, $0["id"] as Int64) < ($1["date"], $1["id"]) }) {
            let id: MessageID = row["id"], sender: String = row["sender_key"], date: Int64 = row["date"]
            if let since, date < since {
                try db.execute(sql: "INSERT OR IGNORE INTO known_sender (account_id, email) VALUES (?, ?)", arguments: [account, sender])
            }
            guard !own.contains(sender), !(row["is_done"] as Bool), let record = try record(id), record.state.mailboxes.isDisjoint(with: settled)
            else { continue }

            if let (key, decision) = decisions(sender), decision == .blocked,
               let decided = policy.rule(key)?.decidedAt?.databaseMillis, date >= decided - tolerance {
                if let action = blockingAction(policy.blockedPlace) { _ = try enqueue(action, on: id) }
                try remember(row["policy_key"])
            } else if let thread = record.threadID, let at = muted[thread], date >= at - tolerance {
                let wakes = MuteRule.wakes(from: try DatabaseJSON.decode([EmailAddress].self, from: row["from_json"]),
                                           to: try DatabaseJSON.decode([EmailAddress].self, from: row["to_json"]),
                                           cc: try DatabaseJSON.decode([EmailAddress].self, from: row["cc_json"]), own: own)
                if wakes {
                    try Store.unmute(thread, account, in: db)
                    muted[thread] = nil
                } else if let inbox = rules.roles[.inbox], record.state.mailboxes.contains(inbox) {
                    if canArchive { _ = try enqueue(.archive, on: id) }
                    try remember(row["policy_key"])
                }
            }
        }
    }

    private func remember(_ key: String) throws {
        try db.execute(sql: "DELETE FROM policy_log WHERE account_id = ? AND at < ?", arguments: [account, now - Self.logAge])
        try db.execute(sql: "INSERT OR IGNORE INTO policy_log (account_id, message_key, at) VALUES (?, ?, ?)", arguments: [account, key, now])
    }
}
