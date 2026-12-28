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

/// A body that has come from the server and is not in the database yet.
package struct DownloadedBody: Sendable {
    package var message: MessageID
    package var raw: Data
    /// nil means the message could not be parsed: `body_state` becomes `failed`.
    package var content: BodyContent?
    package init(message: MessageID, raw: Data, content: BodyContent?) {
        self.message = message; self.raw = raw; self.content = content
    }
}

extension Store {
    /// Saves the source and the parsed body, instead of the previous ones if there were any.
    package func saveBody(raw: Data, content: BodyContent?, message: MessageID, account: AccountID) async throws {
        let gone = try await save([DownloadedBody(message: message, raw: raw, content: content)], account: account, replacing: true)
        guard gone.isEmpty else { throw StoreError.messageNotFound }
    }

    /// Saves many bodies as one change: every change makes the list on the screen read its rows again, because a body can
    /// tell something new about a row (an invitation, an attachment, a mailing list, a preview). Messages that already
    /// have a body keep it.
    /// - Returns: the messages that are no longer in the database.
    @discardableResult
    package func saveBodies(_ bodies: [DownloadedBody], account: AccountID) async throws -> Set<MessageID> {
        try await save(bodies, account: account, replacing: false)
    }

    /// A body whose files are on the disk.
    private struct WrittenBody: Sendable {
        var message: MessageID
        var content: BodyContent?
        var directory: String
        var rawPath: String
        var partPaths: [String]
    }

    private func save(_ bodies: [DownloadedBody], account: AccountID, replacing: Bool) async throws -> Set<MessageID> {
        var written: [WrittenBody] = []
        func erase(_ bodies: [WrittenBody]) {
            for body in bodies { try? FileManager.default.removeItem(at: fileURL(body.directory)) }
        }
        do {
            for body in bodies { written.append(try writeFiles(body, account: account)) }
            let ready = written, normalize = normalizeText
            let (gone, unused) = try await write { db in
                let index = FullTextIndex(db: db, normalize: normalize)
                var gone: Set<MessageID> = [], unused: [WrittenBody] = []
                for body in ready {
                    let state = try String.fetchOne(db, sql: "SELECT body_state FROM message WHERE id = ?", arguments: [body.message])
                    if state == nil { gone.insert(body.message) }
                    guard let state, replacing || state != BodyState.loaded.rawValue else {
                        unused.append(body)
                        continue
                    }
                    try Self.insertBody(db, body, account: account, index: index)
                }
                return (gone, unused)
            }
            erase(unused)
            return gone
        } catch {
            erase(written)
            throw error
        }
    }

    private func writeFiles(_ body: DownloadedBody, account: AccountID) throws -> WrittenBody {
        let message = body.message, content = body.content
        let directory = "\(account.rawValue)/\(message.rawValue)-\(UUID().uuidString.prefix(8))"
        let root = filesDirectory.appending(path: directory, directoryHint: .isDirectory)
        let rawPath = "\(directory)/message.eml"
        var paths: [String] = []
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try body.raw.write(to: fileURL(rawPath))
            for (index, part) in (content?.parts ?? []).enumerated() {
                let folder = "\(directory)/parts/\(index)"
                try FileManager.default.createDirectory(at: fileURL(folder), withIntermediateDirectories: true)
                let path = "\(folder)/\(Self.safeFilename(part.filename))"
                try part.data.write(to: fileURL(path))
                paths.append(path)
            }
            return WrittenBody(message: message, content: content, directory: directory, rawPath: rawPath, partPaths: paths)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private static func insertBody(_ db: Database, _ body: WrittenBody, account: AccountID, index: FullTextIndex) throws {
        let message = body.message, content = body.content
        let state: BodyState = content == nil ? .failed : .loaded
        try db.execute(sql: "UPDATE message SET body_state = ? WHERE id = ?", arguments: [state.rawValue, message])
        try db.execute(sql: """
            INSERT INTO body (message_id, html, text, search_text, directory, raw_path, fetched_at) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (message_id) DO UPDATE SET html = excluded.html, text = excluded.text, search_text = excluded.search_text,
                directory = excluded.directory, raw_path = excluded.raw_path, fetched_at = excluded.fetched_at
            """, arguments: [message, content?.html, content?.text,
                             content?.searchText == content?.text ? nil : content?.searchText, body.directory, body.rawPath,
                             Date().databaseMillis])
        try db.execute(sql: "DELETE FROM attachment WHERE message_id = ?", arguments: [message])
        try insertInvitation(content?.calendar, message: message, db)
        try insertUnsubscribeOffer(content?.unsubscribe, message: message, db)
        guard let content else { return }
        if let list = content.list { try saveListHeaders(list, message: message, account: account, db) }
        for (part, path) in zip(content.parts, body.partPaths) {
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
        /// Of the raw message, as the server put it. nil: it did not say.
        package var size: Int?
    }

    /// Throws `messageNotFound` also for a message of another account: the same server id may exist there too.
    package func bodyTarget(_ message: MessageID, account: AccountID) async throws -> BodyTarget {
        try await read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT remote_id, body_state, size FROM message WHERE id = ? AND account_id = ?",
                                             arguments: [message, account]) else { throw StoreError.messageNotFound }
            return BodyTarget(remoteID: (row["remote_id"] as String?).map { RemoteMessageID($0) },
                              state: BodyState(rawValue: row["body_state"]) ?? .none, size: row["size"])
        }
    }

    /// Messages without a body among the `count` newest in the container: unread ones first, then the rest, newest first.
    package func messagesWithoutBody(newest count: Int, in mailbox: MailboxID) async throws -> [MessageID] {
        try await read { db in
            try MessageID.fetchAll(db, sql: """
                SELECT id FROM (
                    SELECT m.id, m.body_state, m.remote_id, mm.is_unread, mm.date FROM message_mailbox mm JOIN message m ON m.id = mm.message_id
                    WHERE mm.mailbox_id = ? ORDER BY mm.date DESC, mm.message_id DESC LIMIT ?)
                WHERE body_state = 'none' AND remote_id IS NOT NULL ORDER BY is_unread DESC, date DESC, id DESC
                """, arguments: [mailbox, count])
        }
    }
}
