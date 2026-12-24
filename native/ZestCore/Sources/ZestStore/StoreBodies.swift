import Foundation
import GRDB
import ZestCore

// Bodies and attachments. File layout:
// files/<account>/<message>-<random tag>/
//   message.eml          the original message
//   parts/<n>/<file name>  attachments and inline parts
// The directory is new on every save: the database switches to it in one transaction, and the old one is erased
// after it.

package struct BodyContent: Sendable {
    package struct Part: Sendable {
        package var id: String
        package var filename: String
        package var mimeType: String
        package var contentID: String?
        package var isInline: Bool
        package var data: Data
        package init(id: String, filename: String, mimeType: String, contentID: String?, isInline: Bool, data: Data) {
            self.id = id; self.filename = filename; self.mimeType = mimeType
            self.contentID = contentID; self.isInline = isInline; self.data = data
        }
    }
    package var html: String?
    package var text: String?
    /// Text for search.
    package var searchText: String
    /// A preview from the body; used only if the server did not provide its own.
    package var preview: String
    package var parts: [Part]
    /// The text of the iCalendar part.
    package var calendar: String?
    package var unsubscribe: UnsubscribeOffer?
    package var list: ListHeaders?
    package init(html: String?, text: String?, searchText: String, preview: String, parts: [Part], calendar: String? = nil,
                 unsubscribe: UnsubscribeOffer? = nil, list: ListHeaders? = nil) {
        self.html = html; self.text = text; self.searchText = searchText; self.preview = preview; self.parts = parts
        self.calendar = calendar; self.unsubscribe = unsubscribe; self.list = list
    }
}

extension Store {
    /// Saves the source and the parsed body. `content == nil` means the message could not be parsed:
    /// `body_state` becomes `failed`.
    package func saveBody(raw: Data, content: BodyContent?, message: MessageID, account: AccountID) async throws {
        let directory = "\(account.rawValue)/\(message.rawValue)-\(UUID().uuidString.prefix(8))"
        let root = filesDirectory.appending(path: directory, directoryHint: .isDirectory)
        let rawPath = "\(directory)/message.eml"
        var paths: [String] = []
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try raw.write(to: fileURL(rawPath))
            for (index, part) in (content?.parts ?? []).enumerated() {
                let folder = "\(directory)/parts/\(index)"
                try FileManager.default.createDirectory(at: fileURL(folder), withIntermediateDirectories: true)
                let path = "\(folder)/\(Self.safeFilename(part.filename))"
                try part.data.write(to: fileURL(path))
                paths.append(path)
            }
            let partPaths = paths, normalize = normalizeText
            try await write { db in
                try Self.insertBody(db, content: content, message: message, account: account, directory: directory, rawPath: rawPath,
                                    partPaths: partPaths, index: FullTextIndex(db: db, normalize: normalize))
            }
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private static func insertBody(_ db: Database, content: BodyContent?, message: MessageID, account: AccountID, directory: String,
                                   rawPath: String, partPaths: [String], index: FullTextIndex) throws {
        let state: BodyState = content == nil ? .failed : .loaded
        try db.execute(sql: "UPDATE message SET body_state = ? WHERE id = ?", arguments: [state.rawValue, message])
        guard db.changesCount == 1 else { throw StoreError.messageNotFound }
        try db.execute(sql: """
            INSERT INTO body (message_id, html, text, search_text, directory, raw_path, fetched_at) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (message_id) DO UPDATE SET html = excluded.html, text = excluded.text, search_text = excluded.search_text,
                directory = excluded.directory, raw_path = excluded.raw_path, fetched_at = excluded.fetched_at
            """, arguments: [message, content?.html, content?.text,
                             content?.searchText == content?.text ? nil : content?.searchText, directory, rawPath, Date().databaseMillis])
        try db.execute(sql: "DELETE FROM attachment WHERE message_id = ?", arguments: [message])
        try insertInvitation(content?.calendar, message: message, db)
        try insertUnsubscribeOffer(content?.unsubscribe, message: message, db)
        guard let content else { return }
        if let list = content.list { try saveListHeaders(list, message: message, account: account, db) }
        for (part, path) in zip(content.parts, partPaths) {
            try db.execute(sql: """
                INSERT INTO attachment (message_id, part_id, filename, mime, size, content_id, is_inline, path)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [message, part.id, part.filename, part.mimeType, part.data.count, part.contentID,
                                 part.isInline, path])
        }
        let hasAttachments = content.parts.contains { !$0.isInline }
        try db.execute(sql: "UPDATE message SET has_attachments = ?1 WHERE id = ?2 AND has_attachments <> ?1",
                       arguments: [hasAttachments, message])
        try db.execute(sql: "UPDATE message SET preview = ? WHERE id = ? AND preview = ''", arguments: [content.preview, message])
        let preview = try String.fetchOne(db, sql: "SELECT preview FROM message WHERE id = ?", arguments: [message]) ?? ""
        try index.update(message, preview: preview, body: content.searchText)
    }

    /// A name from a message is foreign input: no path separators, leading dots or excessive length.
    static func safeFilename(_ name: String) -> String {
        let scalars = name.unicodeScalars.map { scalar -> Character in
            scalar == "/" || scalar == ":" || scalar == "\\" || CharacterSet.controlCharacters.contains(scalar)
                ? "_" : Character(scalar)
        }
        var clean = String(String(scalars).drop { $0 == "." }).trimmingCharacters(in: .whitespaces)
        if clean.utf8.count > 200 {
            // Keep the extension: the system chooses the app by it.
            let suffix = clean.lastIndex(of: ".").map { String(clean[$0...]) }.flatMap { $0.utf8.count <= 20 ? $0 : nil } ?? ""
            clean.removeLast(suffix.count)
            while clean.utf8.count + suffix.utf8.count > 200 { clean.removeLast() }
            clean += suffix
        }
        return clean.isEmpty ? "attachment" : clean
    }

    // MARK: - What to load

    package struct BodyTarget: Sendable {
        /// nil means the server id is currently unknown (the message has just been moved).
        package var remoteID: RemoteMessageID?
        package var state: BodyState
    }

    /// Throws `messageNotFound` also for a message of another account: the same server id may exist there too.
    package func bodyTarget(_ message: MessageID, account: AccountID) async throws -> BodyTarget {
        try await read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT remote_id, body_state FROM message WHERE id = ? AND account_id = ?",
                                             arguments: [message, account]) else { throw StoreError.messageNotFound }
            return BodyTarget(remoteID: (row["remote_id"] as String?).map { RemoteMessageID($0) },
                              state: BodyState(rawValue: row["body_state"]) ?? .none)
        }
    }

    /// Messages without a body among the `count` newest in the container, newest first.
    package func messagesWithoutBody(newest count: Int, in mailbox: MailboxID) async throws -> [MessageID] {
        try await read { db in
            try MessageID.fetchAll(db, sql: """
                SELECT id FROM (
                    SELECT m.id, m.body_state, m.remote_id FROM message_mailbox mm JOIN message m ON m.id = mm.message_id
                    WHERE mm.mailbox_id = ? ORDER BY mm.date DESC, mm.message_id DESC LIMIT ?)
                WHERE body_state = 'none' AND remote_id IS NOT NULL
                """, arguments: [mailbox, count])
        }
    }
}
