import Foundation
import GRDB
import ZestCore

// Writing synchronization results. `package` level: only the engine uses it.

/// A synchronization scope in local identifiers.
package enum StoredScope: Hashable, Sendable {
    case account
    case mailbox(MailboxID)

    var key: String {
        switch self {
        case .account: "account"
        case let .mailbox(id): "mailbox:\(id.rawValue)"
        }
    }

    var mailboxID: MailboxID? {
        if case let .mailbox(id) = self { id } else { nil }
    }
}

package struct StoredPaging: Sendable {
    package var firstPageLoaded: Bool
    package var nextToken: PageToken?
    package var reachedEnd: Bool
}

/// The fresh top of a container: pages from the newest messages down to `nextToken`.
package struct MailboxSnapshot: Sendable {
    package var mailbox: MailboxID
    package var headers: [RemoteHeader]
    package var nextToken: PageToken?
    package init(mailbox: MailboxID, headers: [RemoteHeader], nextToken: PageToken?) {
        self.mailbox = mailbox; self.headers = headers; self.nextToken = nextToken
    }
}

extension Store {
    /// A transaction with mail logic: threads and counters are recomputed at the end.
    func mailWrite<T: Sendable>(_ account: AccountID,
                                _ body: @escaping @Sendable (inout MailTransaction) throws -> T) async throws -> T {
        let normalize = normalizeText
        return try await write { db in
            var transaction = try MailTransaction(db, account: account, normalize: normalize)
            let result = try body(&transaction)
            try transaction.finish()
            return result
        }
    }

    /// Remember the backend's properties and return to the queue the actions whose sending was cut short
    /// together with the app.
    package func prepare(_ account: AccountID, capabilities: BackendCapabilities) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE account SET container_kind = ?, server_threads = ? WHERE id = ?",
                           arguments: [capabilities.containerKind.rawValue, capabilities.serverThreads, account])
            guard db.changesCount == 1 else { throw StoreError.accountNotFound }
            try db.execute(sql: "UPDATE pending_action SET state = 'queued' WHERE account_id = ? AND state = 'sending'",
                           arguments: [account])
            try Self.recoverDrafts(db, account: account)
        }
    }

    // MARK: - Containers

    /// Brings the set of containers to the server's.
    /// - Parameter updateCounts: false means the numbers in the response may have become stale on the way;
    ///   update everything except them.
    package func replaceMailboxes(_ mailboxes: [RemoteMailbox], account: AccountID, updateCounts: Bool) async throws {
        let normalize = normalizeText
        try await write { db in
            // Folders that disappeared: their messages may turn up elsewhere (a rename), so they are detached.
            var before = try MailTransaction(db, account: account, normalize: normalize)
            let remoteIDs = Set(mailboxes.map(\.id.rawValue))
            let gone = try Row.fetchAll(db, sql: "SELECT id, remote_id FROM mailbox WHERE account_id = ?", arguments: [account])
                .filter { !remoteIDs.contains($0["remote_id"]) }.map { $0["id"] as MailboxID }
            for mailbox in gone where before.rules.kind == .folders {
                for record in try before.records(where: "id IN (SELECT message_id FROM message_mailbox WHERE mailbox_id = ?)",
                                                 [mailbox]) {
                    try before.remove(record)
                }
            }
            for mailbox in gone { try db.execute(sql: "DELETE FROM mailbox WHERE id = ?", arguments: [mailbox]) }
            try before.finish()

            for (position, mailbox) in mailboxes.enumerated() {
                try db.execute(sql: """
                    INSERT INTO mailbox (account_id, remote_id, kind, role, name, position) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                    ON CONFLICT (account_id, remote_id) DO UPDATE SET kind = ?3, role = ?4, name = ?5, position = ?6
                    WHERE kind <> ?3 OR role IS NOT ?4 OR name <> ?5 OR position <> ?6
                    """, arguments: [account, mailbox.id.rawValue, mailbox.kind.rawValue, mailbox.role?.rawValue,
                                     mailbox.name, position])
                if updateCounts {
                    try db.execute(sql: """
                        UPDATE mailbox SET server_unread = ?1, server_total = ?2
                        WHERE account_id = ?3 AND remote_id = ?4 AND (server_unread IS NOT ?1 OR server_total IS NOT ?2)
                        """, arguments: [mailbox.unreadCount, mailbox.totalCount, account, mailbox.id.rawValue])
                }
            }
            for mailbox in mailboxes {
                try db.execute(sql: """
                    UPDATE mailbox SET parent_id = (SELECT p.id FROM mailbox p WHERE p.account_id = ?1 AND p.remote_id = ?2)
                    WHERE account_id = ?1 AND remote_id = ?3
                      AND parent_id IS NOT (SELECT p.id FROM mailbox p WHERE p.account_id = ?1 AND p.remote_id = ?2)
                    """, arguments: [account, mailbox.parentID?.rawValue, mailbox.id.rawValue])
            }
            var after = try MailTransaction(db, account: account, normalize: normalize)
            try after.touchAllMailboxes()
            try after.finish()
        }
    }

    /// The server gave these containers other ids: the local ones stay. The cursors are spoiled on purpose, because the
    /// messages have other ids too and only a rebuild finds that out.
    package func mailboxesRenamed(_ ids: [RemoteMailboxID: RemoteMailboxID], account: AccountID) async throws {
        try await write { db in
            for (old, new) in ids {
                try db.execute(sql: "UPDATE OR IGNORE mailbox SET remote_id = ? WHERE account_id = ? AND remote_id = ?",
                               arguments: [new.rawValue, account, old.rawValue])
                try db.execute(sql: """
                    UPDATE sync_state SET cursor = ? WHERE account_id = ?
                      AND mailbox_id = (SELECT id FROM mailbox WHERE account_id = ?2 AND remote_id = ?3)
                    """, arguments: [Data("renamed".utf8), account, new.rawValue])
            }
        }
    }

    /// A map from server container ids to local ones.
    package func mailboxMap(of account: AccountID) async throws -> [RemoteMailboxID: MailboxID] {
        try await read { db in
            var map: [RemoteMailboxID: MailboxID] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, remote_id FROM mailbox WHERE account_id = ?", arguments: [account]) {
                map[RemoteMailboxID(row["remote_id"] as String)] = row["id"]
            }
            return map
        }
    }

    /// nil also for a container of another account.
    package func remoteID(of mailbox: MailboxID, account: AccountID) async throws -> RemoteMailboxID? {
        try await read { db in
            try String.fetchOne(db, sql: "SELECT remote_id FROM mailbox WHERE id = ? AND account_id = ?", arguments: [mailbox, account])
                .map { RemoteMailboxID($0) }
        }
    }

    /// nil: the server doesn't know the thread, or it belongs to another account.
    package func remoteID(of thread: ThreadID, account: AccountID) async throws -> RemoteThreadID? {
        try await read { db in
            try String.fetchOne(db, sql: "SELECT remote_id FROM thread WHERE id = ? AND account_id = ?", arguments: [thread, account])
                .map { RemoteThreadID($0) }
        }
    }

    package func storedPaging(of mailbox: MailboxID) async throws -> StoredPaging {
        try await read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM mailbox_paging WHERE mailbox_id = ?", arguments: [mailbox])
            else { return StoredPaging(firstPageLoaded: false, nextToken: nil, reachedEnd: false) }
            return StoredPaging(firstPageLoaded: row["first_page_loaded"],
                                nextToken: (row["next_token"] as String?).map { PageToken($0) }, reachedEnd: row["reached_end"])
        }
    }

    /// Opened containers (the first page is loaded) and how many messages each has. Inbox comes first.
    package func loadedMailboxes(of account: AccountID) async throws -> [(id: MailboxID, messageCount: Int)] {
        try await read { db in
            try Row.fetchAll(db, sql: """
                SELECT b.id, (SELECT COUNT(*) FROM message_mailbox mm WHERE mm.mailbox_id = b.id AND \(Self.isLoaded("mm.date", in: "b.id"))) AS count
                FROM mailbox b JOIN mailbox_paging g ON g.mailbox_id = b.id
                WHERE b.account_id = ? AND g.first_page_loaded = 1 ORDER BY b.role IS NOT 'inbox', b.position
                """, arguments: [account]).map { (id: $0["id"] as MailboxID, messageCount: $0["count"] as Int) }
        }
    }

    // MARK: - Cursors

    package func cursor(of scope: StoredScope, account: AccountID) async throws -> SyncCursor? {
        try await read { db in
            try Data.fetchOne(db, sql: "SELECT cursor FROM sync_state WHERE account_id = ? AND scope = ?",
                              arguments: [account, scope.key]).map(SyncCursor.init(rawValue:))
        }
    }

    package func setCursor(_ cursor: SyncCursor, of scope: StoredScope, account: AccountID) async throws {
        try await write { db in try Self.save(cursor, of: scope, account: account, in: db) }
    }

    /// Scopes that have a cursor. Inbox comes first.
    package func trackedScopes(of account: AccountID) async throws -> [StoredScope] {
        try await read { db in
            try Row.fetchAll(db, sql: """
                SELECT s.scope, s.mailbox_id FROM sync_state s LEFT JOIN mailbox b ON b.id = s.mailbox_id
                WHERE s.account_id = ? ORDER BY b.role IS NOT 'inbox', b.position
                """, arguments: [account]).map { ($0["mailbox_id"] as MailboxID?).map(StoredScope.mailbox) ?? .account }
        }
    }

    private static func save(_ cursor: SyncCursor, of scope: StoredScope, account: AccountID, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO sync_state (account_id, scope, mailbox_id, cursor, updated_at) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT (account_id, scope) DO UPDATE SET cursor = excluded.cursor, updated_at = excluded.updated_at
            """, arguments: [account, scope.key, scope.mailboxID, cursor.rawValue, Date().databaseMillis])
    }

    // MARK: - Messages

    /// A batch of changes and the new cursor in one transaction: either everything is applied or the batch will
    /// come again. Returns the rows the database did not have before.
    @discardableResult
    package func apply(_ batch: ChangeBatch, scope: StoredScope, account: AccountID) async throws -> [MessageID] {
        try await mailWrite(account) { mail in
            for id in batch.removals { try mail.remove(remoteID: id.rawValue) }
            let inserted = try batch.upserts.compactMap { try mail.upsert($0, source: .changes) }
            try mail.applyPolicy(to: inserted)
            try Self.save(batch.nextCursor, of: scope, account: account, in: mail.db)
            return inserted
        }
    }

    /// Messages found by a server search. Positions in lists don't change. Returns the local ids of all `ids`
    /// that are in the database, in the same order.
    package func applyFound(_ headers: [RemoteHeader], ids: [RemoteMessageID], account: AccountID,
                            skipping: Set<RemoteMessageID> = []) async throws -> [MessageID] {
        guard !headers.isEmpty else { return try await localIDs(ids, account: account) }
        return try await mailWrite(account) { mail in
            try mail.applyPolicy(to: headers.filter { !skipping.contains($0.id) }.compactMap { try mail.upsert($0, source: .page) })
            return try Self.localIDs(ids, account: account, in: mail.db)
        }
    }

    package func localIDs(_ ids: [RemoteMessageID], account: AccountID) async throws -> [MessageID] {
        try await read { db in try Self.localIDs(ids, account: account, in: db) }
    }

    private static func localIDs(_ ids: [RemoteMessageID], account: AccountID, in db: Database) throws -> [MessageID] {
        let statement = try db.cachedStatement(sql: """
            SELECT id FROM message WHERE account_id = ? AND remote_id = ? AND detached_at IS NULL
            """)
        return try ids.compactMap { try MessageID.fetchOne(statement, arguments: [account, $0.rawValue]) }
    }

    /// Which of the messages the database does not know yet.
    package func unknown(_ ids: [RemoteMessageID], account: AccountID) async throws -> [RemoteMessageID] {
        try await read { db in
            let statement = try db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM message WHERE account_id = ? AND remote_id = ?)")
            return try ids.filter { try Bool.fetchOne(statement, arguments: [account, $0.rawValue]) != true }
        }
    }

    /// A container page. Returns how many messages were added to the list: new to the database and those
    /// already in it but below the loaded part.
    /// - Parameter requested: the token it was requested with. If the container was rebuilt meanwhile, the
    ///   messages are written but the position in the list stays new.
    /// - Parameter skipping: messages about which fresher information arrived after the page was requested.
    @discardableResult
    package func apply(_ page: HeaderPage, mailbox: MailboxID, requested: PageToken?, account: AccountID,
                       skipping: Set<RemoteMessageID> = []) async throws -> Int {
        try await mailWrite(account) { mail in
            let current = try Row.fetchOne(mail.db, sql: "SELECT next_token, loaded_until FROM mailbox_paging WHERE mailbox_id = ?",
                                           arguments: [mailbox])
            let bound: Int64? = current?["loaded_until"]
            var added = 0, inserted: [MessageID] = []
            for header in page.headers where !skipping.contains(header.id) {
                let id = try mail.upsert(header, source: .page)
                if let id { inserted.append(id) }
                if id != nil || bound.map({ header.date.databaseMillis < $0 }) == true { added += 1 }
            }
            try mail.applyPolicy(to: inserted)
            if current == nil || (current?["next_token"] as String?) == requested?.rawValue {
                // Paging of the list may have been restarted: then the boundary is below this page and stays
                // where it is.
                let last = page.headers.map(\.date.databaseMillis).min()
                try Self.savePaging(mailbox, next: page.nextToken, until: [bound, last].compactMap { $0 }.min(), in: mail.db)
            }
            return added
        }
    }

    /// Restart paging of the container: the server no longer accepts the saved token.
    package func restartPaging(of mailbox: MailboxID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE mailbox_paging SET next_token = NULL, reached_end = 0 WHERE mailbox_id = ?",
                           arguments: [mailbox])
        }
    }

    private static func savePaging(_ mailbox: MailboxID, next: PageToken?, until: Int64?, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO mailbox_paging (mailbox_id, first_page_loaded, next_token, reached_end, loaded_until)
            SELECT id, 1, ?2, ?3, ?4 FROM mailbox WHERE id = ?1
            ON CONFLICT (mailbox_id) DO UPDATE SET first_page_loaded = 1, next_token = ?2, reached_end = ?3, loaded_until = ?4
            """, arguments: [mailbox, next?.rawValue, next == nil, until])
    }

    /// Rebuild of a scope after `resetRequired`: everything missing from the fresh pages is removed, the rest
    /// is updated.
    ///
    /// There is nothing to check messages older than the loaded pages against, so they are removed from the
    /// database too (and will come back on scrolling). Messages with unfinished actions are an exception: we
    /// don't touch them unless the server has explicitly shown that the message is no longer in the container.
    ///
    /// - Parameter started: when the rebuild began. Ids retired earlier are forgotten: the mailbox may have
    ///   been recreated on the server. So pages requested before a rebuild must not be applied after it (the
    ///   engine sees to that).
    package func rebuild(_ scope: StoredScope, from snapshots: [MailboxSnapshot], cursor: SyncCursor, started: Date,
                         account: AccountID) async throws {
        try await mailWrite(account) { mail in
            try mail.db.execute(sql: "DELETE FROM retired_remote_id WHERE account_id = ? AND retired_at < ?",
                                arguments: [account, started.databaseMillis])
            let seen = Set(snapshots.flatMap { $0.headers.map(\.id.rawValue) })
            // The lower boundary of what was checked; nil means the container was read completely.
            var bounds: [MailboxID: Int64?] = [:]
            for snapshot in snapshots {
                bounds[snapshot.mailbox] = .some(snapshot.nextToken == nil ? nil : snapshot.headers.last?.date.databaseMillis)
            }
            let known: [MailTransaction.Record]
            switch scope {
            case .account:
                known = try mail.records(where: "account_id = ? AND remote_id IS NOT NULL", [account])
            case let .mailbox(id):
                known = try mail.records(where: """
                    remote_id IS NOT NULL AND id IN (
                        SELECT message_id FROM message_mailbox WHERE mailbox_id = ?1
                        UNION SELECT message_id FROM server_state)
                    """, [id]).filter { record in
                        try (mail.serverState(of: record.id) ?? record.state).mailboxes.contains(id)
                    }
            }
            for record in known where !seen.contains(record.remoteID ?? "") {
                let actions = try mail.actions(of: record.id)
                let server = try mail.serverState(of: record.id) ?? record.state
                // The message should have been in the fresh pages, but it is not there.
                let isGone = server.mailboxes.contains { mailbox in
                    guard let bound = bounds[mailbox] else { return false }
                    return bound.map { record.date > $0 } ?? true
                }
                if mail.rules.kind == .labels, actions.contains(where: { $0.action.isLocation && $0.mayHaveRun }) {
                    // We removed it from the container ourselves.
                    continue
                }
                if isGone {
                    try mail.remove(record, retiring: false)
                } else if actions.isEmpty {
                    // There is nothing to check against. The id may still be valid, so we don't consider it
                    // retired.
                    if mail.rules.kind == .folders { try mail.detach(record) } else { try mail.delete(record) }
                }
            }
            var inserted: [MessageID] = []
            for snapshot in snapshots {
                for header in snapshot.headers { if let id = try mail.upsert(header, source: .page) { inserted.append(id) } }
                try Self.savePaging(snapshot.mailbox, next: snapshot.nextToken,
                                    until: snapshot.headers.map(\.date.databaseMillis).min(), in: mail.db)
            }
            try mail.applyPolicy(to: inserted)
            try Self.save(cursor, of: scope, account: account, in: mail.db)
        }
    }

    /// The folder was read completely by a pass that began at `date`. Messages that survived it are alive at
    /// the same time as their twins that appeared earlier: these are independent copies and must no longer be
    /// merged.
    package func separateTwins(in mailbox: MailboxID, before date: Date) async throws {
        let limit = date.databaseMillis
        let condition = """
            twin_of IS NOT NULL AND discovered_at < ?
            AND twin_of IN (SELECT message_id FROM message_mailbox WHERE mailbox_id = ?)
            """
        let hasWork = try await read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM message WHERE \(condition))", arguments: [limit, mailbox]) ?? false
        }
        guard hasWork else { return }
        try await write { db in
            try db.execute(sql: "UPDATE message SET twin_of = NULL WHERE \(condition)", arguments: [limit, mailbox])
        }
    }

    /// Cleanup after a full synchronization that began at `date`: whatever disappeared earlier and has not
    /// turned up since will not turn up any more. Messages are deleted together with their files.
    package func purgeLost(before date: Date, account: AccountID) async throws {
        let limit = date.databaseMillis
        let hasWork = try await read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM message WHERE detached_at < ?1 AND remote_id IS NULL AND account_id = ?3)
                    OR EXISTS(SELECT 1 FROM message WHERE unresolved_at < ?1 AND account_id = ?3)
                    OR EXISTS(SELECT 1 FROM retired_remote_id WHERE retired_at < ?2 AND account_id = ?3)
                """, arguments: [limit, limit - MailTransaction.twinWindow, account]) ?? false
        }
        guard hasWork else { return }
        try await mailWrite(account) { mail in
            // One that still has its server id waits for `deletePermanently`.
            for record in try mail.records(where: "detached_at < ? AND remote_id IS NULL AND account_id = ?", [limit, account]) {
                try mail.delete(record)
            }
            for record in try mail.records(where: "unresolved_at < ? AND account_id = ?", [limit, account]) {
                try mail.detach(record)
            }
            try mail.db.execute(sql: "DELETE FROM retired_remote_id WHERE account_id = ? AND retired_at < ?",
                                arguments: [account, limit - MailTransaction.twinWindow])
        }
    }
}
