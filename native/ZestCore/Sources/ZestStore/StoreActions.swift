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

/// What an action has changed: where the message was and where the action put it, or the mark it had.
package struct MessageChange: Hashable, Sendable {
    package var id: MessageID
    var before: Set<MailboxID> = []
    var after: Set<MailboxID> = []
    /// nil: the action did not change this mark.
    var wasRead: Bool?
    var wasFlagged: Bool?
}

extension Store {
    /// Applies an action to messages and queues it. The visible state and counters change at once. Returns true
    /// if there is something to send after collapsing.
    @discardableResult
    package func enqueue(_ action: MessageAction, messages: [MessageID], account: AccountID) async throws -> Bool {
        try await mailWrite(account) { mail in
            var hasWork = false
            for id in messages { hasWork = try mail.enqueue(action, on: id).hasWork || hasWork }
            return hasWork
        }
    }

    /// The same, but returns what `undo` needs: only the messages the action has changed.
    package func enqueueUndoable(_ action: MessageAction, messages: [MessageID], account: AccountID) async throws -> [MessageChange] {
        try await mailWrite(account) { mail in try messages.compactMap { try mail.enqueue(action, on: $0).change } }
    }

    /// Takes back earlier actions. It is one more action in the queue: if the earlier one has not been sent yet, neither
    /// of them will be; otherwise the server gets the opposite one after it. Later changes of other kinds stay.
    package func undo(_ changes: [MessageChange], account: AccountID) async throws {
        try await mailWrite(account) { mail in
            for change in changes {
                guard let record = try mail.record(change.id), !record.isDetached else { continue }
                if let value = change.wasRead, value != record.state.isRead { _ = try mail.enqueue(.setRead(value), on: change.id) }
                if let value = change.wasFlagged, value != record.state.isFlagged {
                    _ = try mail.enqueue(.setFlagged(value), on: change.id)
                }
                if let action = mail.rules.inverse(before: change.before, after: change.after, current: record.state.mailboxes) {
                    _ = try mail.enqueue(action, on: change.id)
                }
            }
        }
    }

    /// Server ids of messages with actions the server has not performed yet.
    package func remoteIDsWithUnsentActions(account: AccountID) async throws -> Set<RemoteMessageID> {
        try await read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT DISTINCT m.remote_id FROM pending_action p JOIN message m ON m.id = p.message_id
                WHERE p.account_id = ? AND p.state IN ('queued', 'sending') AND m.remote_id IS NOT NULL
                """, arguments: [account]).map { RemoteMessageID($0) })
        }
    }

    /// The server has deleted these messages for good.
    package func forget(_ ids: [RemoteMessageID], account: AccountID) async throws {
        try await mailWrite(account) { mail in
            for id in ids {
                if mail.rules.kind == .folders { try mail.retire(id.rawValue) }
                if let record = try mail.record(remoteID: id.rawValue) { try mail.delete(record) }
            }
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
                if outgoing.action == .deletePermanently, mail.rules.kind == .folders {
                    // The id is remembered, so a late page cannot bring the message back. With labels there is no such
                    // memory: the row stays until the action is settled.
                    try mail.retire(item.remoteID.rawValue)
                    try mail.delete(record)
                    continue
                }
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
                if let record = try mail.record(item.messageID) { try mail.recompute(try mail.revealed(record)) }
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
                if action == .deletePermanently {
                    try mail.delete(record)
                    continue
                }
                let movedAgain = try mail.actions(of: record.id).contains { $0.action.isLocation && $0.mayHaveRun }
                if action.isLocation, !movedAgain, record.remoteID == nil {
                    // The target folder has been read and the message is not in it: it was deleted on the
                    // server.
                    if try mail.isCondemned(record.id) {
                        try mail.delete(record)
                    } else if !record.isDetached {
                        try mail.detach(record)
                    }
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
