import GRDB
import ZestCore

/// Writes to message_fts. The only place where text gets into the index, so it is always normalized. (Rows are
/// deleted by a trigger together with the message.)
struct FullTextIndex {
    let db: Database
    let normalize: Store.TextNormalizer

    func insert(_ id: MessageID, subject: String, addresses: [EmailAddress], preview: String, body: String) throws {
        try db.cachedStatement(sql: """
            INSERT INTO message_fts (rowid, subject, participants, preview, body_text) VALUES (?, ?, ?, ?, ?)
            """).execute(arguments: [id, normalize(subject), participants(addresses), normalize(preview), normalize(body)])
    }

    func update(_ id: MessageID, subject: String, addresses: [EmailAddress], preview: String) throws {
        try db.execute(sql: "UPDATE message_fts SET subject = ?, participants = ?, preview = ? WHERE rowid = ?",
                       arguments: [normalize(subject), participants(addresses), normalize(preview), id])
    }

    func update(_ id: MessageID, preview: String, body: String) throws {
        try db.execute(sql: "UPDATE message_fts SET preview = ?, body_text = ? WHERE rowid = ?",
                       arguments: [normalize(preview), normalize(body), id])
    }

    private func participants(_ addresses: [EmailAddress]) -> String {
        normalize(addresses.map { [$0.name, $0.email].compactMap { $0 }.joined(separator: " ") }.joined(separator: "\n"))
    }
}

extension Store {
    /// Rebuilds the search index from messages and bodies. Needed when the text normalizer has changed. One
    /// transaction: until it ends, search uses the old index. Takes seconds on a large mailbox.
    public func reindexFullText() async throws {
        let normalize = normalizeText
        try await write { db in
            let index = FullTextIndex(db: db, normalize: normalize)
            try db.execute(sql: "DELETE FROM message_fts")
            let rows = try Row.fetchCursor(db, sql: """
                SELECT m.id, m.subject, m.from_json, m.to_json, m.cc_json, m.preview, COALESCE(b.search_text, b.text, '') AS body
                FROM message m LEFT JOIN body b ON b.message_id = m.id
                """)
            while let row = try rows.next() {
                let addresses = try ["from_json", "to_json", "cc_json"].flatMap {
                    try DatabaseJSON.decode([EmailAddress].self, from: row[$0])
                }
                try index.insert(row["id"], subject: row["subject"], addresses: addresses, preview: row["preview"],
                                 body: row["body"])
            }
        }
    }
}
