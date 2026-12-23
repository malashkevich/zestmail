import Foundation
import GRDB
import ZestCore

// People from the correspondence: material for address suggestions.
extension Store {
    /// Everyone who occurs in the account's messages, with a summary of the correspondence. Trash, Junk and
    /// drafts don't count: otherwise suggestions would offer spammers.
    ///
    /// Reads all messages of the account. On a large mailbox this takes fractions of a second, so it is not for
    /// every keystroke: the result is kept in memory and refreshed when `newestMessage` changes.
    public func correspondents(of account: AccountID) -> StoreQuery<[Correspondent]> {
        query { db in
            let owner = Self.addressKey(try String.fetchOne(db, sql: "SELECT email FROM account WHERE id = ?",
                                                            arguments: [account]) ?? "")
            let rows = try Row.fetchCursor(db, sql: """
                SELECT m.from_json, m.to_json, m.cc_json, m.date FROM message m
                WHERE m.account_id = ?1 AND m.detached_at IS NULL AND m.is_draft = 0
                  AND m.id NOT IN (SELECT mm.message_id FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id
                                   WHERE b.account_id = ?1 AND b.role IN ('trash', 'junk'))
                ORDER BY m.date DESC, m.id DESC
                """, arguments: [account])
            var summary = CorrespondentSummary(own: try Self.aliases(of: account, in: db).union([owner]))
            while let row = try rows.next() {
                let date = Date(databaseMillis: row["date"])
                let from: String = row["from_json"], to: String = row["to_json"], cc: String = row["cc_json"]
                try summary.add(from: from, to: to, cc: cc, date: date)
            }
            return summary.people
        }
    }

    /// Changes when new messages appear in the database.
    public func newestMessage(of account: AccountID) -> StoreQuery<MessageID?> {
        // A message id does not change, so only insertions and deletions are observed.
        query(regions: [Table("message").select(Column("id"))]) { db in
            try MessageID.fetchOne(db, sql: "SELECT id FROM message WHERE account_id = ? ORDER BY id DESC LIMIT 1", arguments: [account])
        }
    }
}

/// A summary of messages going from newest to oldest.
private struct CorrespondentSummary {
    /// All of the user's addresses.
    let own: Set<String>
    private(set) var people: [Correspondent] = []
    private var positions: [String: Int] = [:]
    /// The same address lists repeat in thousands of messages, and parsing JSON is the most expensive part.
    private var parsed: [String: [(position: Int, isOwner: Bool)]] = [:]

    init(own: Set<String>) { self.own = own }

    mutating func add(from: String, to: String, cc: String, date: Date) throws {
        var isOwn = false
        for author in try list(from) {
            if author.isOwner { isOwn = true; continue }
            people[author.position].received += 1
            see(author.position, date)
        }
        for recipient in try list(to) where isOwn && !recipient.isOwner {
            people[recipient.position].sent += 1
            if people[recipient.position].lastSent == nil { people[recipient.position].lastSent = date }
            see(recipient.position, date)
        }
        _ = try list(cc)
    }

    private mutating func see(_ position: Int, _ date: Date) {
        if people[position].lastSeen == nil { people[position].lastSeen = date }
    }

    private mutating func list(_ json: String) throws -> [(position: Int, isOwner: Bool)] {
        if json == "[]" { return [] }
        if let known = parsed[json] { return known }
        var result: [(position: Int, isOwner: Bool)] = []
        for address in try DatabaseJSON.decode([EmailAddress].self, from: json) {
            let key = Store.addressKey(address.email)
            guard !key.isEmpty else { continue }
            let name = address.name.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
            if let known = positions[key] {
                if people[known].address.name == nil { people[known].address.name = name }
                result.append((known, own.contains(key)))
            } else {
                positions[key] = people.count
                result.append((people.count, own.contains(key)))
                people.append(Correspondent(address: EmailAddress(name: name, email: address.email)))
            }
        }
        parsed[json] = result
        return result
    }
}
