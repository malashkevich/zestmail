import Foundation
import GRDB
import ZestCore

// Mailing lists: how to leave them and which ones the user has left.
//
// The offer is read from the header of the raw message when its body is saved. For the bodies saved before there was such
// a table, `message.has_unsubscribe` is NULL, and the engine looks through their files once (`saveUnsubscribeOffer`).
// A message without a loaded body has no offer here: the lists of messages ask servers only for `ListHeaders`, and an offer
// takes the whole header. Which lists there are is in StoreLists.

/// How the user left a list.
public enum UnsubscribeWay: String, Sendable, Codable {
    /// The sender's server accepted the request.
    case request
    /// A message was sent.
    case mail
    /// On a page: the user said so.
    case page
}

/// The offer of one message, and whether the user has already left its list.
public struct MessageUnsubscribe: Hashable, Sendable {
    public var offer: UnsubscribeOffer
    /// See `MailSubscription.id`.
    public var list: String
    public var unsubscribed: Unsubscribed?

    public struct Unsubscribed: Hashable, Sendable {
        public var date: Date
        public var way: UnsubscribeWay
    }
}

extension Store {
    /// nil if the message offers no way to unsubscribe, or its body is not loaded yet.
    public func unsubscribe(of message: MessageID) -> StoreQuery<MessageUnsubscribe?> {
        StoreQuery(reader: writer, regions: nil) { db in try Self.unsubscribe(of: message, in: db) }
    }

    static func unsubscribe(of message: MessageID, in db: Database) throws -> MessageUnsubscribe? {
        try Row.fetchOne(db, sql: """
            SELECT u.list_key, u.offer_json, l.at, l.way FROM unsubscribe_offer u JOIN message m ON m.id = u.message_id
            LEFT JOIN unsubscribed_list l ON l.account_id = m.account_id AND l.list_key = u.list_key
            WHERE u.message_id = ?
            """, arguments: [message]).map { row in
            MessageUnsubscribe(offer: try DatabaseJSON.decode(UnsubscribeOffer.self, from: row["offer_json"]), list: row["list_key"],
                               unsubscribed: unsubscribed(row))
        }
    }

    static func unsubscribed(_ row: Row) -> MessageUnsubscribe.Unsubscribed? {
        guard let at = row["at"] as Int64?, let way = (row["way"] as String?).flatMap(UnsubscribeWay.init) else { return nil }
        return .init(date: Date(databaseMillis: at), way: way)
    }

    // MARK: - For the engine

    /// The user has left the list of this message (nil: has not, after all). Survives the messages themselves.
    package func setUnsubscribed(_ way: UnsubscribeWay?, listOf message: MessageID, account: AccountID) async throws {
        try await write { db in
            guard let list = try String.fetchOne(db, sql: """
                SELECT u.list_key FROM unsubscribe_offer u JOIN message m ON m.id = u.message_id WHERE m.id = ? AND m.account_id = ?
                """, arguments: [message, account]) else { throw StoreError.messageNotFound }
            try db.execute(sql: "DELETE FROM unsubscribe_failure WHERE account_id = ? AND list_key = ?", arguments: [account, list])
            guard let way else {
                return try db.execute(sql: "DELETE FROM unsubscribed_list WHERE account_id = ? AND list_key = ?", arguments: [account, list])
            }
            try db.execute(sql: """
                INSERT INTO unsubscribed_list (account_id, list_key, way, at) VALUES (?, ?, ?, ?)
                ON CONFLICT (account_id, list_key) DO UPDATE SET way = excluded.way, at = excluded.at
                """, arguments: [account, list, way.rawValue, Date().databaseMillis])
        }
    }

    /// An attempt to leave the list of this message has failed.
    /// - Parameter reason: for display.
    package func saveUnsubscribeFailure(_ reason: String, listOf message: MessageID, account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: """
                INSERT INTO unsubscribe_failure (account_id, list_key, message, at)
                    SELECT m.account_id, u.list_key, ?, ? FROM unsubscribe_offer u JOIN message m ON m.id = u.message_id WHERE m.id = ? AND m.account_id = ?
                ON CONFLICT (account_id, list_key) DO UPDATE SET message = excluded.message, at = excluded.at
                """, arguments: [reason, Date().databaseMillis, message, account])
        }
    }

    static func insertUnsubscribeOffer(_ offer: UnsubscribeOffer?, message: MessageID, _ db: Database) throws {
        try db.execute(sql: "UPDATE message SET has_unsubscribe = ? WHERE id = ?", arguments: [offer != nil, message])
        try db.execute(sql: "DELETE FROM unsubscribe_offer WHERE message_id = ?", arguments: [message])
        guard let offer else { return }
        let from = try DatabaseJSON.decode([EmailAddress].self, from: String.fetchOne(db, sql: "SELECT from_json FROM message WHERE id = ?", arguments: [message]) ?? "[]")
        let list = offer.listID ?? from.first?.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        try db.execute(sql: "INSERT INTO unsubscribe_offer (message_id, list_key, offer_json) VALUES (?, ?, ?)",
                       arguments: [message, list, try DatabaseJSON.encode(offer)])
    }

    /// - Parameter offer: nil if there turned out to be none.
    package func saveUnsubscribeOffer(_ offer: UnsubscribeOffer?, message: MessageID, account: AccountID) async throws {
        try await write { db in
            // The message may have been deleted or loaded anew meanwhile.
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM message WHERE id = ? AND account_id = ? AND has_unsubscribe IS NULL)",
                                    arguments: [message, account]) == true else { return }
            try Self.insertUnsubscribeOffer(offer, message: message, db)
        }
    }

    /// Loaded messages nobody has looked for an offer in, newest first, and the files with their sources.
    package func bodiesWithoutUnsubscribeCheck(account: AccountID, limit: Int) async throws -> [(MessageID, URL)] {
        try await read { [self] db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, b.raw_path FROM message m JOIN body b ON b.message_id = m.id
                WHERE m.account_id = ? AND m.body_state = 'loaded' AND m.has_unsubscribe IS NULL ORDER BY m.date DESC LIMIT ?
                """, arguments: [account, limit]).map { ($0["id"], filesDirectory.appending(path: $0["raw_path"] as String)) }
        }
    }
}
