import Foundation
import GRDB
import ZestCore

// Mailing lists and bulk senders, by the headers of the messages.
//
// `list_message` has a row for every message sent to many people. The headers come with the synchronization
// (`RemoteHeader.list`); for the messages that came before the app asked for them, `message.list_examined` is 0, and the
// engine looks them through in the background. How to leave a list is in `unsubscribe_offer`, known once a body is loaded.

/// A mailing list, or a sender of bulk mail.
public struct MailSubscription: Identifiable, Hashable, Sendable {
    public struct Failure: Hashable, Sendable {
        public var date: Date
        /// For display.
        public var message: String
    }

    /// The `List-Id`, or the address of the sender if the messages have none. Unique within an account.
    public var id: String
    /// The sender of the newest message.
    public var sender: EmailAddress
    /// Known messages, those in Trash and Junk not counted.
    public var messageCount: Int
    public var unreadCount: Int
    /// In the last 30 days.
    public var recentCount: Int
    public var inboxCount: Int
    public var lastDate: Date
    /// The newest message.
    public var latest: MessageID
    /// The newest message with a link to unsubscribe, `SyncEngine.unsubscribe(from:)` takes it. nil: the sender offers no way
    /// to leave, all one can do is clean up.
    public var latestOffering: MessageID?
    /// What `latestOffering` offers; nil until its body is loaded, see `SyncEngine.unsubscribeOffer(of:)`.
    public var offer: UnsubscribeOffer?
    public var unsubscribed: MessageUnsubscribe.Unsubscribed?
    /// Messages that came after the user had left.
    public var countSinceUnsubscribed: Int
    /// The last attempt to leave did not work out. nil after a successful one.
    public var failure: Failure?
}

/// How many messages have been looked through for signs of a mailing list.
public struct ListCoverage: Hashable, Sendable {
    public var examined: Int
    public var total: Int
    public var isComplete: Bool { examined >= total }
    public init(examined: Int = 0, total: Int = 0) { self.examined = examined; self.total = total }
}

extension Store {
    public static let recentPeriod: TimeInterval = 30 * 86_400

    /// Lists and bulk senders the account gets mail from, the most numerous first. Only by the messages in the database:
    /// see `listCoverage(of:)`.
    public func subscriptions(of account: AccountID, now: Date = Date()) -> StoreQuery<[MailSubscription]> {
        let recent = now.addingTimeInterval(-Self.recentPeriod).databaseMillis
        return query { db in
            // With MAX(), SQLite takes the other columns from the row that has the maximum.
            var offering: [String: (id: MessageID, offer: String?)] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT o.list_key, o.id, u.offer_json FROM (
                    SELECT l.list_key, m.id, MAX(m.date) FROM \(Self.listed) AND l.offers = 1 GROUP BY l.list_key) o
                LEFT JOIN unsubscribe_offer u ON u.message_id = o.id
                """, arguments: [account]) { offering[row["list_key"]] = (row["id"], row["offer_json"]) }
            var failures: [String: MailSubscription.Failure] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT list_key, message, at FROM unsubscribe_failure WHERE account_id = ?", arguments: [account]) {
                failures[row["list_key"]] = .init(date: Date(databaseMillis: row["at"]), message: row["message"])
            }
            return try Row.fetchAll(db, sql: """
                SELECT l.list_key, m.id, m.from_json, MAX(m.date) AS last, COUNT(*) AS total, SUM(m.is_read = 0) AS unread,
                    SUM(m.date >= ?2) AS recent, SUM(m.date > COALESCE(e.at, \(Int64.max))) AS since, e.at, e.way,
                    SUM(m.id IN (SELECT mm.message_id FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id
                                 WHERE b.account_id = ?1 AND b.role = 'inbox')) AS inbox
                FROM \(Self.listed(joining: "LEFT JOIN unsubscribed_list e ON e.account_id = l.account_id AND e.list_key = l.list_key"))
                GROUP BY l.list_key ORDER BY total DESC, last DESC, l.list_key
                """, arguments: [account, recent]).map { row in
                let key: String = row["list_key"], offer = offering[key]
                let from = try DatabaseJSON.decode([EmailAddress].self, from: row["from_json"])
                return MailSubscription(
                    id: key, sender: from.first ?? EmailAddress(email: key), messageCount: row["total"], unreadCount: row["unread"],
                    recentCount: row["recent"], inboxCount: row["inbox"], lastDate: Date(databaseMillis: row["last"]), latest: row["id"],
                    latestOffering: offer?.id, offer: try offer?.offer.map { try DatabaseJSON.decode(UnsubscribeOffer.self, from: $0) },
                    unsubscribed: Self.unsubscribed(row), countSinceUnsubscribed: row["since"], failure: failures[key])
            }
        }
    }

    /// The messages of a list, newest first: what "Archive All" and "Delete All" take. Those in Trash and Junk are left out.
    public func messages(ofList list: String, account: AccountID, onlyInInbox: Bool = false) -> StoreQuery<[MessageID]> {
        query { db in
            let inbox = onlyInInbox ? """
                AND m.id IN (SELECT mm.message_id FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id
                             WHERE b.account_id = ?1 AND b.role = 'inbox')
                """ : ""
            return try MessageID.fetchAll(db, sql: "SELECT m.id FROM \(Self.listed) AND l.list_key = ?2 \(inbox) ORDER BY m.date DESC, m.id DESC",
                                          arguments: [account, list])
        }
    }

    /// Whom the messages of a list are from, the most frequent first: a discussion list has many.
    public func senders(ofList list: String, account: AccountID) -> StoreQuery<[EmailAddress]> {
        query { db in
            var seen: Set<String> = []
            return try String.fetchAll(db, sql: """
                SELECT m.from_json FROM \(Self.listed) AND l.list_key = ?2 GROUP BY m.from_json ORDER BY COUNT(*) DESC, MAX(m.date) DESC
                """, arguments: [account, list])
                .flatMap { try DatabaseJSON.decode([EmailAddress].self, from: $0).prefix(1) }.filter { seen.insert(Self.addressKey($0.email)).inserted }
        }
    }

    public func listCoverage(of account: AccountID) -> StoreQuery<ListCoverage> {
        query { db in
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE account_id = ? AND detached_at IS NULL", arguments: [account]) ?? 0
            let left = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE account_id = ? AND list_examined = 0 AND detached_at IS NULL",
                                        arguments: [account]) ?? 0
            return ListCoverage(examined: total - left, total: total)
        }
    }

    /// Messages of lists; `?1` is the account. Ends inside WHERE.
    private static let listed = listed(joining: "")
    private static func listed(joining join: String) -> String {
        """
        list_message l JOIN message m ON m.id = l.message_id \(join)
        WHERE l.account_id = ?1 AND m.detached_at IS NULL
            AND m.id NOT IN (SELECT mm.message_id FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id
                             WHERE b.account_id = ?1 AND b.role IN ('trash', 'junk'))
        """
    }

    // MARK: - For the engine

    package struct ListTarget: Sendable {
        package var id: MessageID
        /// The source of the message, if it is on this Mac.
        package var file: URL?
        package var remoteID: RemoteMessageID?
    }

    /// Messages nobody has looked through yet, newest first: those whose source is on this Mac, or the others the server
    /// knows.
    package func messagesWithoutListCheck(account: AccountID, downloaded: Bool, except skipped: Set<MessageID>, limit: Int) async throws -> [ListTarget] {
        try await read { [self] db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT m.id, m.remote_id, b.raw_path FROM message m LEFT JOIN body b ON b.message_id = m.id
                WHERE m.account_id = ? AND m.list_examined = 0 AND m.detached_at IS NULL
                    AND \(downloaded ? "b.raw_path IS NOT NULL" : "b.raw_path IS NULL AND m.remote_id IS NOT NULL")
                ORDER BY m.date DESC
                """, arguments: [account])
            var found: [ListTarget] = []
            while found.count < limit, let row = try rows.next() {
                guard !skipped.contains(row["id"]) else { continue }
                found.append(ListTarget(id: row["id"], file: (row["raw_path"] as String?).map { filesDirectory.appending(path: $0) },
                                        remoteID: (row["remote_id"] as String?).map { RemoteMessageID($0) }))
            }
            return found
        }
    }

    package func saveListHeaders(_ lists: [MessageID: ListHeaders], account: AccountID) async throws {
        try await write { db in
            for (message, list) in lists { try Self.saveListHeaders(list, message: message, account: account, db) }
        }
    }

    /// The first word about a message is the last one: its header never changes.
    static func saveListHeaders(_ list: ListHeaders, message: MessageID, account: AccountID, _ db: Database) throws {
        try db.cachedStatement(sql: "UPDATE message SET list_examined = 1 WHERE id = ? AND account_id = ? AND list_examined = 0")
            .execute(arguments: [message, account])
        guard db.changesCount == 1, list.isBulk else { return }
        let from = try String.fetchOne(db, sql: "SELECT from_json FROM message WHERE id = ?", arguments: [message]) ?? "[]"
        guard let key = try listKey(list.listID, from: from) else { return }
        // There is a row already if it was made from the offer, see the migration.
        try db.execute(sql: """
            INSERT INTO list_message (message_id, account_id, list_key, offers) VALUES (?, ?, ?, ?)
            ON CONFLICT (message_id) DO UPDATE SET list_key = excluded.list_key, offers = excluded.offers
            """, arguments: [message, account, key, list.offersUnsubscribe])
    }

    /// See `MailSubscription.id`. nil: neither a list nor a sender.
    static func listKey(_ listID: String?, from json: String) throws -> String? {
        if let listID { return listID }
        let sender = try DatabaseJSON.decode([EmailAddress].self, from: json).first.map { addressKey($0.email) }
        return sender?.isEmpty == false ? sender : nil
    }
}
