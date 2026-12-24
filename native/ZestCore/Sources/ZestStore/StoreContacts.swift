import Foundation
import GRDB
import ZestCore

// The address book. The engine brings the server's lists; the user's own contacts and edits live only on this Mac, so the
// interface writes them directly. An edit of a contact from the server is kept beside the server's values and wins over
// them. If the server deletes a contact the user has edited, it stays as the user's own.

public struct Contact: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        /// Saved by the user in the server's address book.
        case saved
        /// Collected by the server itself.
        case other
        /// Made on this Mac.
        case local
    }
    public var id: ContactID
    public var accountID: AccountID
    public var kind: Kind
    public var name: String?
    /// The main address first.
    public var emails: [String]
    public var note: String
    /// A contact from the server with the user's own name or addresses.
    public var isEdited: Bool
    /// The user knows this person: saved, made or edited the contact.
    public var isSaved: Bool { kind != .other || isEdited || !note.isEmpty }
}

/// The latest message of a conversation with somebody.
public struct PersonConversation: Identifiable, Hashable, Sendable {
    public var accountID: AccountID
    public var row: MessageRow
    public var id: MessageID { row.id }
}

extension Store {
    // MARK: - For the interface

    /// The contacts of all accounts, unordered. `AddressBook` makes people of them.
    public func contacts() -> StoreQuery<[Contact]> {
        query { db in
            try Row.fetchAll(db, sql: "SELECT * FROM contact ORDER BY id").map(Contact.init(row:))
        }
    }

    @discardableResult
    public func addContact(name: String?, emails: [String], note: String = "", account: AccountID) async throws -> ContactID {
        try await write { db in
            try db.execute(sql: "INSERT INTO contact (account_id, list, name, emails_json, note) VALUES (?, 'local', ?, ?, ?)",
                           arguments: [account, Self.nonEmpty(name), try DatabaseJSON.encode(Self.clean(emails)), note])
            return ContactID(rawValue: db.lastInsertedRowID)
        }
    }

    /// For a contact from the server only what differs from the server is kept, so its other changes still arrive.
    public func updateContact(_ id: ContactID, name: String?, emails: [String], note: String) async throws {
        try await write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM contact WHERE id = ?", arguments: [id]) else { return }
            let name = Self.nonEmpty(name), json = try DatabaseJSON.encode(Self.clean(emails))
            if row["list"] as String == Contact.Kind.local.rawValue {
                try db.execute(sql: "UPDATE contact SET name = ?, emails_json = ?, note = ? WHERE id = ?", arguments: [name, json, note, id])
            } else {
                // An empty name of the user's is an edit too, NULL is not.
                let ownName = name == row["name"] as String? ? nil : name ?? ""
                let ownEmails = json == row["emails_json"] as String ? nil : json
                try db.execute(sql: "UPDATE contact SET own_name = ?, own_emails_json = ?, note = ? WHERE id = ?",
                               arguments: [ownName, ownEmails, note, id])
            }
        }
    }

    /// Drops the user's name and addresses of a contact from the server. The note stays.
    public func restoreContact(_ id: ContactID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE contact SET own_name = NULL, own_emails_json = NULL WHERE id = ?", arguments: [id])
        }
    }

    /// Only a contact made on this Mac can be deleted: there is no access to change the server's address book.
    public func removeContact(_ id: ContactID) async throws {
        try await write { db in try db.execute(sql: "DELETE FROM contact WHERE id = ? AND list = 'local'", arguments: [id]) }
    }

    /// The latest conversations with a person in all accounts, newest first, one message of each. Trash, Junk and drafts
    /// don't count.
    public func conversations(with emails: [String], limit: Int = 10) -> StoreQuery<[PersonConversation]> {
        let keys = Set(emails.map(Self.addressKey)).subtracting([""])
        return query { db in
            guard !keys.isEmpty else { return [] }
            // LIKE only narrows the rows down: an address can be a part of a longer one.
            let patterns = keys.sorted().map { "%\"\($0.replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_"))\"%" }
            let match = patterns.map { _ in "(m.from_json || m.to_json || m.cc_json) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ")
            let rows = try Row.fetchCursor(db, sql: """
                SELECT m.account_id AS person_account, m.cc_json, \(MessageRow.columns)
                FROM message m LEFT JOIN thread t ON t.id = m.thread_id
                WHERE m.detached_at IS NULL AND m.is_draft = 0 AND (\(match))
                  AND m.id NOT IN (SELECT mm.message_id FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id
                                   WHERE b.role IN ('trash', 'junk'))
                ORDER BY m.date DESC, m.id DESC
                """, arguments: StatementArguments(patterns))
            var found: [PersonConversation] = [], threads: Set<ThreadID> = []
            while found.count < limit, let row = try rows.next() {
                let message = try MessageRow(row: row)
                let people = try message.from + message.to + DatabaseJSON.decode([EmailAddress].self, from: row["cc_json"])
                guard people.contains(where: { keys.contains(Self.addressKey($0.email)) }) else { continue }
                if let thread = message.threadID, !threads.insert(thread).inserted { continue }
                found.append(PersonConversation(accountID: row["person_account"], row: message))
            }
            return found
        }
    }

    // MARK: - For the engine

    package func contactCursor(of list: ContactList, account: AccountID) async throws -> SyncCursor? {
        try await read { db in
            try Data.fetchOne(db, sql: "SELECT cursor FROM contact_list WHERE account_id = ? AND list = ?", arguments: [account, list.rawValue])
                .map(SyncCursor.init(rawValue:))
        }
    }

    /// - Parameter isFull: `changes` is the whole list, whatever is not in it is gone.
    package func applyContacts(_ changes: ContactChanges, in list: ContactList, isFull: Bool, account: AccountID) async throws {
        try await write { db in
            for contact in changes.upserts {
                try db.cachedStatement(sql: """
                    INSERT INTO contact (account_id, list, remote_id, name, emails_json) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (account_id, list, remote_id) DO UPDATE SET name = excluded.name, emails_json = excluded.emails_json
                    WHERE name IS NOT excluded.name OR emails_json <> excluded.emails_json
                    """).execute(arguments: [account, list.rawValue, contact.id.rawValue, Self.nonEmpty(contact.name),
                                             try DatabaseJSON.encode(Self.clean(contact.emails))])
            }
            var gone = Set(changes.removals.map(\.rawValue))
            if isFull {
                gone.formUnion(try String.fetchAll(db, sql: "SELECT remote_id FROM contact WHERE account_id = ? AND list = ?",
                                                   arguments: [account, list.rawValue]))
                gone.subtract(changes.upserts.map(\.id.rawValue))
            }
            for id in gone {
                let arguments: StatementArguments = [account, list.rawValue, id]
                let this = "account_id = ? AND list = ? AND remote_id = ?"
                try db.execute(sql: """
                    UPDATE contact SET list = 'local', remote_id = NULL, name = CASE WHEN own_name IS NULL THEN name ELSE NULLIF(own_name, '') END,
                        emails_json = COALESCE(own_emails_json, emails_json), own_name = NULL, own_emails_json = NULL
                    WHERE \(this) AND (own_name IS NOT NULL OR own_emails_json IS NOT NULL OR note <> '')
                    """, arguments: arguments)
                try db.execute(sql: "DELETE FROM contact WHERE \(this)", arguments: arguments)
            }
            try db.execute(sql: """
                INSERT INTO contact_list (account_id, list, cursor) VALUES (?, ?, ?)
                ON CONFLICT (account_id, list) DO UPDATE SET cursor = excluded.cursor
                """, arguments: [account, list.rawValue, changes.nextCursor?.rawValue])
        }
    }

    static func savedAddresses(in db: Database) throws -> Set<String> {
        let contacts = try Row.fetchAll(db, sql: "SELECT * FROM contact").map(Contact.init(row:))
        return Set(contacts.lazy.filter(\.isSaved).flatMap(\.emails).map(addressKey))
    }

    /// Without empty and repeated ones.
    private static func clean(_ emails: [String]) -> [String] {
        var seen: Set<String> = [""]
        return emails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { seen.insert(addressKey($0)).inserted }
    }
}

extension Contact {
    init(row: Row) throws {
        let ownName: String? = row["own_name"], ownEmails: String? = row["own_emails_json"], name: String? = row["name"]
        self.init(id: row["id"], accountID: row["account_id"], kind: Kind(rawValue: row["list"]) ?? .local,
                  name: ownName.map { $0.isEmpty ? nil : $0 } ?? name,
                  emails: try DatabaseJSON.decode([String].self, from: ownEmails ?? row["emails_json"]),
                  note: row["note"], isEdited: ownName != nil || ownEmails != nil)
    }
}
