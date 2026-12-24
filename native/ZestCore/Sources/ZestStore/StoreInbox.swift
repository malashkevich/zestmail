import Foundation
import GRDB
import ZestCore

// Smart Inbox: the user's decisions. They live only on this Mac, so, unlike mail, the interface writes them
// directly, without the engine. The caller applies the rules (ZestSmartInbox in the app).

/// Everything the rules need to know, except the messages themselves.
public struct InboxState: Hashable, Sendable {
    public enum Mode: String, Sendable { case smart, newest }
    public var mode: Mode
    /// Addresses in lowercase, in the order they were added.
    public var vips: [String]
    /// Who the user wrote to personally. Addresses in lowercase.
    public var writtenTo: Set<String>
    /// Importance set by hand.
    public var marks: [MessageID: Bool]
    /// Addresses the user writes from, except the mailbox address: the known identities and those learned from Sent.
    public var aliases: Set<String>
    /// Addresses of the people the user has saved, in lowercase, whichever account their contact belongs to. Not those
    /// the server has collected by itself.
    public var savedContacts: Set<String>

    public init(mode: Mode = .smart, vips: [String] = [], writtenTo: Set<String> = [], marks: [MessageID: Bool] = [:],
                aliases: Set<String> = [], savedContacts: Set<String> = []) {
        self.mode = mode; self.vips = vips; self.writtenTo = writtenTo; self.marks = marks; self.aliases = aliases
        self.savedContacts = savedContacts
    }
}

extension Store {
    public func inboxState(of account: AccountID) -> StoreQuery<InboxState> {
        // Messages here only translate mark keys into ids, so there is no need to observe flags and texts.
        let regions: [any DatabaseRegionConvertible & Sendable] = [
            Table("account").select(Column("inbox_mode")), Table("inbox_vip"), Table("inbox_mark"), Table("written_to"),
            Table("message").select(Column("remote_id"), Column("rfc_message_id")), Table("message_mailbox"),
            Table("identity").select(Column("email_key")), Table("contact"),
        ]
        return query(regions: regions) { db in
            var state = InboxState()
            state.mode = try String.fetchOne(db, sql: "SELECT inbox_mode FROM account WHERE id = ?", arguments: [account])
                .flatMap(InboxState.Mode.init(rawValue:)) ?? .smart
            state.vips = try String.fetchAll(db, sql: "SELECT email FROM inbox_vip WHERE account_id = ? ORDER BY id",
                                             arguments: [account])
            state.writtenTo = try String.fetchSet(db, sql: "SELECT email FROM written_to WHERE account_id = ?",
                                                  arguments: [account])
            state.aliases = try Self.aliases(of: account, in: db)
            state.savedContacts = try Self.savedAddresses(in: db)
            let marks = try Row.fetchCursor(db, sql: """
                SELECT m.id, k.is_important FROM inbox_mark k
                JOIN message m ON m.account_id = k.account_id AND m.rfc_message_id = k.message_key WHERE k.account_id = ?1
                UNION ALL
                SELECT m.id, k.is_important FROM inbox_mark k
                JOIN message m ON m.account_id = k.account_id AND m.remote_id = substr(k.message_key, 8)
                WHERE k.account_id = ?1 AND k.message_key LIKE 'remote:%' AND COALESCE(m.rfc_message_id, '') = ''
                """, arguments: [account])
            while let row = try marks.next() { state.marks[row["id"]] = row["is_important"] }
            return state
        }
    }

    /// Every address the user writes from, including the mailbox address.
    public func ownAddresses(of account: AccountID) async throws -> Set<String> {
        try await query { db in
            let owner = try String.fetchOne(db, sql: "SELECT email FROM account WHERE id = ?", arguments: [account]) ?? ""
            return try Self.aliases(of: account, in: db).union([Self.addressKey(owner)])
        }.fetch()
    }

    /// The addresses set up for the account, and those in Sent: mail there was written by the user, whatever address it
    /// went out from.
    static func aliases(of account: AccountID, in db: Database) throws -> Set<String> {
        let lists = try String.fetchAll(db, sql: """
            SELECT DISTINCT m.from_json FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id
            JOIN message m ON m.id = mm.message_id WHERE b.account_id = ? AND b.role = 'sent' AND m.is_draft = 0
            """, arguments: [account])
        let owner = addressKey(try String.fetchOne(db, sql: "SELECT email FROM account WHERE id = ?", arguments: [account]) ?? "")
        return Set(try lists.flatMap { try DatabaseJSON.decode([EmailAddress].self, from: $0) }.map { addressKey($0.email) })
            .union(try String.fetchAll(db, sql: "SELECT email_key FROM identity WHERE account_id = ?", arguments: [account]))
            .subtracting(["", owner])
    }

    public func setInboxMode(_ mode: InboxState.Mode, account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE account SET inbox_mode = ? WHERE id = ?", arguments: [mode.rawValue, account])
        }
    }

    public func setVIP(_ email: String, _ isVIP: Bool, account: AccountID) async throws {
        let key = Self.addressKey(email)
        guard !key.isEmpty else { return }
        try await write { db in
            try db.execute(sql: isVIP ? "INSERT OR IGNORE INTO inbox_vip (account_id, email) VALUES (?, ?)"
                : "DELETE FROM inbox_vip WHERE account_id = ? AND email = ?", arguments: [account, key])
        }
    }

    /// The message's importance set by hand; nil gives the decision back to the rules.
    public func setImportance(_ isImportant: Bool?, of message: MessageID) async throws {
        try await write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT account_id, remote_id, rfc_message_id FROM message WHERE id = ?",
                                             arguments: [message]) else { throw StoreError.messageNotFound }
            let account: AccountID = row["account_id"], rfc: String? = row["rfc_message_id"], remote: String? = row["remote_id"]
            guard let key = rfc.flatMap({ $0.isEmpty ? nil : $0 }) ?? remote.map({ "remote:\($0)" }) else { return }
            guard let isImportant else {
                return try db.execute(sql: "DELETE FROM inbox_mark WHERE account_id = ? AND message_key = ?",
                                      arguments: [account, key])
            }
            try db.execute(sql: """
                INSERT INTO inbox_mark (account_id, message_key, is_important) VALUES (?, ?, ?)
                ON CONFLICT (account_id, message_key) DO UPDATE SET is_important = excluded.is_important
                """, arguments: [account, key, isImportant])
        }
    }

    static func rememberWrittenTo(_ recipients: [EmailAddress], account: AccountID, in db: Database) throws {
        for recipient in recipients {
            let key = addressKey(recipient.email)
            guard !key.isEmpty else { continue }
            try db.cachedStatement(sql: "INSERT OR IGNORE INTO written_to (account_id, email) VALUES (?, ?)")
                .execute(arguments: [account, key])
        }
    }

    static func addressKey(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
