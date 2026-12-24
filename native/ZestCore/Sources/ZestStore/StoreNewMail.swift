import Foundation
import GRDB
import ZestCore

// What deserves a notification: mail that has just arrived in Inbox.

extension Store {
    /// How far a message's date may lag behind the previous synchronization: the server shows mail with a delay,
    /// and this Mac's clock may be off.
    static let newMailTolerance: TimeInterval = 60 * 60

    /// Some of these unread messages wait in the Screener.
    package func screens(anyOf ids: [MessageID], account: AccountID) async throws -> Bool {
        guard !ids.isEmpty else { return false }
        return try await read { db in
            guard let inbox = try Self.inbox(of: account, in: db) else { return false }
            let held = try Self.screened(in: inbox, db)
            guard !held.senders.isEmpty else { return false }
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM message_mailbox mm JOIN message m ON m.id = mm.message_id
                    WHERE mm.mailbox_id = ?1 AND mm.is_unread = 1 AND m.id IN (SELECT value FROM json_each(?2))
                      AND NOT (1 \(held.condition("m.id"))))
                """, arguments: [inbox, DatabaseJSON.encode(ids.map(\.rawValue))] + held.arguments) ?? false
        }
    }

    /// Which of the rows inserted by synchronization are new mail for the user, oldest first.
    ///
    /// Not every unknown message in Inbox is new: another client can mark an old one unread or move it back from the
    /// archive. So the message must be younger than the previous synchronization and belong to the loaded part of
    /// the list. The user's own mail, drafts and what has already been read are left out, and so is what the policy has
    /// dealt with (StorePolicy): mail from blocked senders and in muted conversations, senders who wait in the Screener.
    /// - Parameter since: when the scope was last read before these messages.
    package func newMail(among ids: [MessageID], since: Date, account: AccountID) async throws -> [MessageID] {
        guard !ids.isEmpty else { return [] }
        let limit = since.addingTimeInterval(-Self.newMailTolerance).databaseMillis
        return try await read { db in
            // Until the first page is loaded this is still the first synchronization.
            guard let inbox = try MailboxID.fetchOne(db, sql: """
                SELECT b.id FROM mailbox b JOIN mailbox_paging g ON g.mailbox_id = b.id
                WHERE b.account_id = ? AND b.role = 'inbox' AND g.first_page_loaded = 1 ORDER BY b.position LIMIT 1
                """, arguments: [account]) else { return [] }
            let owner = try String.fetchOne(db, sql: "SELECT email FROM account WHERE id = ?", arguments: [account]) ?? ""
            let own = try Self.aliases(of: account, in: db).union([Self.addressKey(owner)])
            let screened = try Self.screened(in: inbox, db)
            var found: [(id: MessageID, date: Int64)] = []
            for chunk in ids.chunks(of: 500) {
                // A twin is the same message moved here from another folder.
                let rows = try Row.fetchAll(db, sql: """
                    SELECT m.id, m.date, m.from_json FROM message m
                    JOIN message_mailbox mm ON mm.message_id = m.id AND mm.mailbox_id = ?
                    WHERE m.is_read = 0 AND m.is_draft = 0 AND m.twin_of IS NULL AND m.date >= ?
                      AND \(Self.isLoaded("m.date", in: "mm.mailbox_id"))
                      AND NOT EXISTS (SELECT 1 FROM message_mailbox s JOIN mailbox b ON b.id = s.mailbox_id
                                      WHERE s.message_id = m.id AND b.role = 'sent')
                      AND NOT EXISTS (SELECT 1 FROM policy_log p WHERE p.account_id = m.account_id AND p.message_key = \(Self.policyKey))
                      AND m.id IN (\(databaseQuestionMarks(count: chunk.count))) \(screened.condition("m.id"))
                    """, arguments: [inbox, limit] + StatementArguments(chunk) + screened.arguments)
                for row in rows {
                    let from = try DatabaseJSON.decode([EmailAddress].self, from: row["from_json"])
                    guard !from.contains(where: { own.contains(Self.addressKey($0.email)) }) else { continue }
                    found.append((row["id"], row["date"]))
                }
            }
            return found.sorted { ($0.date, $0.id.rawValue) < ($1.date, $1.id.rawValue) }.map(\.id)
        }
    }

    /// When the scope's cursor was last moved. nil means there is no cursor yet.
    package func cursorDate(of scope: StoredScope, account: AccountID) async throws -> Date? {
        try await read { db in
            try Int64.fetchOne(db, sql: "SELECT updated_at FROM sync_state WHERE account_id = ? AND scope = ?",
                               arguments: [account, scope.key]).map(Date.init(databaseMillis:))
        }
    }

    /// Unread messages in Inbox, all that are in the database.
    public func unreadInInbox(of account: AccountID) -> StoreQuery<Set<MessageID>> {
        query { db in
            try MessageID.fetchSet(db, sql: """
                SELECT mm.message_id FROM message_mailbox mm JOIN mailbox b ON b.id = mm.mailbox_id
                WHERE b.account_id = ? AND b.role = 'inbox' AND mm.is_unread = 1
                """, arguments: [account])
        }
    }
}
