import Foundation
import GRDB
import ZestCore

// The action queue. `package` level: only the engine uses it.

/// Identical actions on different messages that can be sent in one request.
package struct OutgoingActions: Sendable {
    package struct Item: Sendable {
        package var id: ActionID
        package var messageID: MessageID
        package var remoteID: RemoteMessageID
        /// Which attempt this is, starting from 1.
        package var attempt: Int
    }
    package var action: MessageAction
    package var items: [Item]
    package init(action: MessageAction, items: [Item]) { self.action = action; self.items = items }
}

/// An action the server has performed that still shields the message from stale responses.
package struct ConfirmedAction: Sendable {
    package var id: ActionID
    package var mailboxes: Set<MailboxID>
}

extension Store {
    /// Applies an action to messages and queues it. The visible state and counters change at once. Returns true
    /// if there is something to send after collapsing.
    @discardableResult
    package func enqueue(_ action: MessageAction, messages: [MessageID], account: AccountID) async throws -> Bool {
        try await mailWrite(account) { mail in
            var hasWork = false
            for id in messages {
                guard let record = try mail.record(id), !record.isDetached else { continue }
                let existing = try mail.actions(of: id)
                let queued = existing.filter { !$0.mayHaveRun }
                let sent = existing.filter(\.mayHaveRun)
                let server = try mail.serverState(of: id) ?? record.state
                let base = mail.rules.replay(sent.map(\.action), over: server)
                let (keep, addNew) = mail.rules.collapse(queued.map(\.action), adding: action, base: base)

                try mail.saveServerState(server, of: id)
                for (index, item) in queued.enumerated() where !keep.contains(index) {
                    try mail.db.execute(sql: "DELETE FROM pending_action WHERE id = ?", arguments: [item.id])
                }
                if addNew {
                    // A mark whose sending failed is replaced by a new one of the same kind in any case:
                    // whether or not the server performed it, the last one sets the outcome.
                    for item in sent where item.state == .queued && action.supersedesFlag(item.action) {
                        try mail.db.execute(sql: "DELETE FROM pending_action WHERE id = ?", arguments: [item.id])
                    }
                    try mail.db.execute(sql: """
                        INSERT INTO pending_action (account_id, message_id, mutation_json, created_at) VALUES (?, ?, ?, ?)
                        """, arguments: [account, id, try DatabaseJSON.encode(action), mail.now])
                    hasWork = true
                }
                try mail.recompute(record)
            }
            return hasWork
        }
    }

    /// Takes the next batch from the queue and marks it as being sent. The order of one message's actions is
    /// kept. Messages whose server id is currently unknown wait.
    package func takeActions(account: AccountID, limit: Int) async throws -> OutgoingActions? {
        try await write { db in
            // An action is ready if the message has no unsent ones before it.
            let ready = """
                FROM pending_action p JOIN message m ON m.id = p.message_id
                WHERE p.account_id = ? AND p.state = 'queued' AND m.remote_id IS NOT NULL
                  AND NOT EXISTS (SELECT 1 FROM pending_action q
                                  WHERE q.message_id = p.message_id AND q.id < p.id AND q.state IN ('queued', 'sending'))
                """
            guard let json = try String.fetchOne(db, sql: "SELECT p.mutation_json \(ready) ORDER BY p.id LIMIT 1",
                                                 arguments: [account]) else { return nil }
            let items = try Row.fetchAll(db, sql: """
                SELECT p.id, p.message_id, p.attempts, m.remote_id \(ready) AND p.mutation_json = ? ORDER BY p.id LIMIT ?
                """, arguments: [account, json, limit]).map { row in
                OutgoingActions.Item(id: row["id"], messageID: row["message_id"],
                                     remoteID: RemoteMessageID(row["remote_id"] as String),
                                     attempt: (row["attempts"] as Int) + 1)
            }
            for item in items {
                try db.execute(sql: "UPDATE pending_action SET state = 'sending', attempts = ? WHERE id = ?",
                               arguments: [item.attempt, item.id])
            }
            return OutgoingActions(action: try DatabaseJSON.decode(MessageAction.self, from: json), items: items)
        }
    }

    /// Return to the queue: the request failed but can be retried.
    /// - Parameter neverSent: the request definitely did not reach the server, the attempt does not count.
    package func requeue(_ outgoing: OutgoingActions, neverSent: Bool) async throws {
        let ids = outgoing.items.map(\.id)
        try await write { db in
            for id in ids {
                try db.execute(sql: """
                    UPDATE pending_action SET state = 'queued', attempts = MAX(0, attempts - ?) WHERE id = ? AND state = 'sending'
                    """, arguments: [neverSent ? 1 : 0, id])
            }
        }
    }

    /// The server has performed the actions. They stay in the database as `confirmed` until a synchronization
    /// started later finishes: until then, responses assembled before the actions were performed may arrive.
    package func confirm(_ outgoing: OutgoingActions, account: AccountID) async throws {
        try await mailWrite(account) { mail in
            for item in outgoing.items {
                guard let record = try mail.record(item.messageID),
                      let (old, new) = try mail.acknowledge(outgoing.action, of: item.messageID) else { continue }
                try mail.db.execute(sql: "UPDATE pending_action SET state = 'confirmed' WHERE id = ?", arguments: [item.id])
                if mail.rules.kind == .folders, old.mailboxes != new.mailboxes, record.remoteID == item.remoteID.rawValue {
                    // The message has moved, the previous id is no longer valid. The target folder will bring
                    // the new one.
                    try mail.retire(item.remoteID.rawValue)
                    try mail.markUnresolved(record.id)
                }
                try mail.recompute(record)
            }
        }
    }

    /// The server refused: the actions are undone, the reason stays in `failedActions(of:)`.
    package func fail(_ items: [OutgoingActions.Item], failure: ActionFailure, account: AccountID) async throws {
        try await mailWrite(account) { mail in
            for item in items {
                try mail.db.execute(sql: """
                    UPDATE pending_action SET state = 'failed', failure_code = ?, failure_message = ? WHERE id = ?
                    """, arguments: [failure.code.rawValue, failure.message, item.id])
                if let record = try mail.record(item.messageID) { try mail.recompute(record) }
            }
        }
    }

    package func confirmedActions(of account: AccountID) async throws -> [ConfirmedAction] {
        try await read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.id, s.state_json FROM pending_action p LEFT JOIN server_state s ON s.message_id = p.message_id
                WHERE p.account_id = ? AND p.state = 'confirmed' ORDER BY p.id
                """, arguments: [account]).map { row in
                let state = try (row["state_json"] as String?).map { try DatabaseJSON.decode(MessageState.self, from: $0) }
                return ConfirmedAction(id: row["id"], mailboxes: state?.mailboxes ?? [])
            }
        }
    }

    /// A synchronization started after the actions were performed has finished: from now on we trust the
    /// server.
    package func settle(_ ids: [ActionID], account: AccountID) async throws {
        guard !ids.isEmpty else { return }
        try await mailWrite(account) { mail in
            for id in ids {
                guard let row = try Row.fetchOne(mail.db, sql: """
                    SELECT message_id, mutation_json FROM pending_action WHERE id = ? AND state = 'confirmed'
                    """, arguments: [id]) else { continue }
                let action = try DatabaseJSON.decode(MessageAction.self, from: row["mutation_json"])
                try mail.db.execute(sql: "DELETE FROM pending_action WHERE id = ?", arguments: [id])
                guard let record = try mail.record(row["message_id"]) else { continue }
                let movedAgain = try mail.actions(of: record.id).contains { $0.action.isLocation && $0.mayHaveRun }
                if action.isLocation, !movedAgain, record.remoteID == nil, !record.isDetached {
                    // The target folder has been read and the message is not in it: it was deleted on the
                    // server.
                    try mail.detach(record)
                }
                if let current = try mail.record(record.id) { try mail.recompute(current) }
            }
        }
    }

    /// Whether the account has actions that have not gone to the server yet.
    package func hasUnsentActions(account: AccountID) async throws -> Bool {
        try await read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM pending_action WHERE account_id = ? AND state IN ('queued', 'sending'))
                """, arguments: [account]) ?? false
        }
    }

    package func failedAction(_ id: ActionID, account: AccountID) async throws -> (action: MessageAction, messageID: MessageID)? {
        try await read { db in
            try Row.fetchOne(db, sql: """
                SELECT message_id, mutation_json FROM pending_action WHERE id = ? AND account_id = ? AND state = 'failed'
                """, arguments: [id, account])
                .map { (action: try DatabaseJSON.decode(MessageAction.self, from: $0["mutation_json"]), messageID: $0["message_id"]) }
        }
    }
}
