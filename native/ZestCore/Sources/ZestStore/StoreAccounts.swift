import Foundation
import GRDB
import ZestCore

// Operations available to the app.
extension Store {
    /// Finds an account by (`kind`, `email`) or creates it. A repeated call updates the name and settings if
    /// they are passed.
    @discardableResult
    public func openAccount(kind: String, email: String, displayName: String? = nil,
                            backendConfig: Data? = nil) async throws -> AccountID {
        try await write { db in
            try db.execute(sql: """
                INSERT INTO account (kind, email, display_name, backend_config, created_at) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (kind, email) DO UPDATE SET
                    display_name = COALESCE(excluded.display_name, display_name),
                    backend_config = COALESCE(excluded.backend_config, backend_config)
                """, arguments: [kind, email, displayName, backendConfig, Date().databaseMillis])
            guard let id = try AccountID.fetchOne(db, sql: "SELECT id FROM account WHERE kind = ? AND email = ?",
                                                  arguments: [kind, email]) else { throw StoreError.accountNotFound }
            try Self.ensureAccountIdentity(of: id, email: email, in: db)
            return id
        }
    }

    /// Deletes the account with all messages and files. Stop its `SyncEngine` first.
    public func removeAccount(_ id: AccountID) async throws {
        try await write { [self] db in
            try db.execute(sql: "DELETE FROM account WHERE id = ?", arguments: [id])
            // The directory itself, together with files no row mentions: a crash could have left them.
            if db.changesCount > 0 {
                try db.execute(sql: "INSERT INTO file_garbage (directory) VALUES (?)", arguments: ["\(id.rawValue)"])
            }
            try refuseOrphanedWrites(db)
        }
    }

    /// Removes the record of a refused action (the user has seen it).
    public func dismissFailedAction(_ id: ActionID) async throws { try await dismissFailedActions([id]) }

    /// All at once: every write wakes the observers.
    public func dismissFailedActions(_ ids: [ActionID]) async throws {
        try await write { db in
            for id in ids { try db.execute(sql: "DELETE FROM pending_action WHERE id = ? AND state = 'failed'", arguments: [id]) }
        }
    }
}
