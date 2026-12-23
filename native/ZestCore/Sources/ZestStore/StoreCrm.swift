import Foundation
import GRDB

// Which messages are in the CRM: Message-ID → the CRM's own record. The mail engine doesn't use it.
extension Store {
    public func crmRecord(for messageKey: String, account: AccountID) async throws -> String? {
        try await read { db in
            try String.fetchOne(db, sql: "SELECT record_id FROM crm_logged WHERE account_id = ? AND message_key = ?",
                                arguments: [account, messageKey])
        }
    }

    /// nil forgets the message.
    public func setCrmRecord(_ record: String?, for messageKey: String, account: AccountID) async throws {
        try await write { db in
            guard let record else {
                return try db.execute(sql: "DELETE FROM crm_logged WHERE account_id = ? AND message_key = ?", arguments: [account, messageKey])
            }
            try db.execute(sql: """
                INSERT INTO crm_logged (account_id, message_key, record_id) VALUES (?, ?, ?)
                ON CONFLICT (account_id, message_key) DO UPDATE SET record_id = excluded.record_id
                """, arguments: [account, messageKey, record])
        }
    }
}
