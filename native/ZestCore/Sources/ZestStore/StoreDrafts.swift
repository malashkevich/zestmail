import Foundation
import GRDB
import ZestCore

// Drafts and outgoing messages.
//
// A draft lives in the database while it is being written, while it is being sent and until its last version is
// written to the server. After that it is an ordinary message of the drafts folder and has no row here. An
// outgoing message is an outbox row attached to a draft:
//   queued → sending → (deleted, the draft is_finished)
//                    → unknown (response lost: first a search in Sent) → queued | sent | unconfirmed
//                    → failed (the server refused; the draft waits for the user)
//                    → accepted (sent, but the copy in Sent is still to be saved; the draft is_finished)
// unconfirmed: the message may have been sent and there is no way to find out. Never sent again by itself; the row
// stays, also while the draft is being edited, until the user sends it, declares it sent or discards it. A row in
// another state with a non-NULL error was unconfirmed before the user sent it again.

/// What the user is writing. Messages and threads use local identifiers.
public struct DraftContent: Hashable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable { case new, reply, forward }
    public var kind: Kind
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    /// What is in the editor.
    public var html: String
    /// The quote below the text: sanitized HTML, not changed in the editor.
    public var quote: String?
    /// Without angle brackets.
    public var inReplyTo: String?
    public var references: [String]
    public var threadID: ThreadID?
    /// The signature `html` started with, as plain text. Only in drafts of earlier versions.
    public var signature: String?
    /// The address the message goes out from, one of `SenderSettings.identities`. nil: the account's own.
    public var from: String?
    /// The signature the message has now, and how it looked when it was put there.
    public var signatureID: SignatureID?
    public var signatureHTML: String?
    /// The messages that were archived together with sending this one: they come back if the sending is undone.
    public var archived: [MessageID]?
    /// Bring the conversation back if nobody replies.
    public var reminder: ReplyReminder?

    public init(kind: Kind = .new, to: [EmailAddress] = [], cc: [EmailAddress] = [], bcc: [EmailAddress] = [],
                subject: String = "", html: String = "", quote: String? = nil, inReplyTo: String? = nil,
                references: [String] = [], threadID: ThreadID? = nil, from: String? = nil) {
        self.kind = kind; self.to = to; self.cc = cc; self.bcc = bcc; self.subject = subject; self.html = html
        self.quote = quote; self.inReplyTo = inReplyTo; self.references = references; self.threadID = threadID
        self.from = from
    }

    public var recipients: [EmailAddress] { to + cc + bcc }
}

/// When to remind of a message nobody has replied to.
public enum ReplyReminder: Hashable, Sendable, Codable {
    /// Counted from the moment the message goes out.
    case days(Int)
    case date(Date)

    public func due(sentAt: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case let .days(count): calendar.date(byAdding: .day, value: count, to: sentAt) ?? sentAt.addingTimeInterval(Double(count) * 86400)
        case let .date(date): date
        }
    }
}

public struct DraftAttachment: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var filename: String
    public var mimeType: String
    public var size: Int
    public var fileURL: URL
}

public struct DraftItem: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable {
        /// Being written or waiting to be saved to the server. The text is why the server did not accept it.
        case editing(problem: String?)
        /// Waiting to be sent; can be undone until `at`.
        case queued(at: Date)
        case sending
        /// The connection dropped in the middle of sending; finding out whether the message was sent.
        case checking
        /// Waits for the user. If `mayHaveBeenSent`, the message is not necessarily unsent.
        case failed(String)
    }
    public var id: DraftID
    public var content: DraftContent
    public var attachments: [DraftAttachment]
    public var state: State
    /// Only with `.failed`: the message was transmitted, but whether the server accepted it is unknown. It is
    /// resolved by `SyncEngine.sendAgain`, `markAsSent` or `discardDraft`.
    public var mayHaveBeenSent: Bool
    public var isOpen: Bool
    public var updatedAt: Date
}

/// A message that is due to be sent or checked.
package struct OutboxItem: Sendable {
    package var draftID: DraftID
    package var rfc822URL: URL
    package var rfcMessageID: String
    package var thread: RemoteThreadID?
    /// Which attempt this is, starting from 1.
    package var attempt: Int
}

package enum DraftWork: Sendable {
    case send(OutboxItem)
    case verify(OutboxItem)
    /// Sent: make sure that Sent has a copy.
    case saveSentCopy(OutboxItem)
    /// Sent or discarded: delete the version on the server.
    case deleteRemote(DraftID, RemoteMessageID)
    case push(DraftItem, replacing: RemoteMessageID?, thread: RemoteThreadID?, revision: Int64)
}

extension Store {
    // MARK: - For the interface

    /// Drafts that are not on the server yet and outgoing messages, newest first.
    public func drafts(of account: AccountID) -> StoreQuery<[DraftItem]> {
        let files = filesDirectory
        return query { db in
            try DraftItem.fetch(db, where: "d.account_id = ? AND d.is_finished = 0", [account], files: files)
        }
    }

    /// Messages that have been sent but whose copies are not in Sent yet. They are not among `drafts(of:)`; until the
    /// copy is saved, the text is only here.
    public func pendingSentCopyCount(of account: AccountID) -> StoreQuery<Int> {
        query { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox WHERE account_id = ? AND state = 'accepted'", arguments: [account]) ?? 0
        }
    }

    public func draft(_ id: DraftID) -> StoreQuery<DraftItem?> {
        let files = filesDirectory
        return query { db in try DraftItem.fetch(db, where: "d.id = ? AND d.is_finished = 0", [id], files: files).first }
    }

    // MARK: - Editing

    package func createDraft(_ content: DraftContent, remoteID: RemoteMessageID? = nil, account: AccountID) async throws -> DraftID {
        let directory = "\(account.rawValue)/draft-\(UUID().uuidString)"
        return try await write { db in
            try db.execute(sql: """
                INSERT INTO draft (account_id, content_json, directory, remote_id, updated_at) VALUES (?, ?, ?, ?, ?)
                """, arguments: [account, try DatabaseJSON.encode(content), directory, remoteID?.rawValue, Date().databaseMillis])
            return DraftID(rawValue: db.lastInsertedRowID)
        }
    }

    /// nil means there is no such draft.
    package func owner(of id: DraftID) async throws -> AccountID? {
        try await read { db in try AccountID.fetchOne(db, sql: "SELECT account_id FROM draft WHERE id = ?", arguments: [id]) }
    }

    /// A draft open in the app or not saved to the server yet that corresponds to this message on the server.
    package func localDraft(for message: MessageID) async throws -> DraftID? {
        try await read { db in
            try DraftID.fetchOne(db, sql: """
                SELECT d.id FROM draft d JOIN message m ON m.account_id = d.account_id AND m.remote_id = d.remote_id
                WHERE m.id = ? AND d.is_finished = 0
                """, arguments: [message])
        }
    }

    /// A message that is already being sent does not change: false.
    @discardableResult
    package func updateDraft(_ id: DraftID, _ content: DraftContent) async throws -> Bool {
        try await write { db in
            try db.execute(sql: """
                UPDATE draft SET content_json = ?, \(Self.edited)
                WHERE id = ? AND is_finished = 0 AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.draft_id = draft.id AND o.state NOT IN ('failed', 'unconfirmed'))
                """, arguments: [try DatabaseJSON.encode(content), Date().databaseMillis, id])
            return db.changesCount == 1
        }
    }

    private static let edited = "is_dirty = 1, push_error = NULL, revision = revision + 1, updated_at = ?"

    /// Not an edit of the message: a repeat of the same message stays the same one.
    package func setArchived(_ messages: [MessageID]?, with id: DraftID) async throws {
        try await write { db in
            guard let json = try String.fetchOne(db, sql: "SELECT content_json FROM draft WHERE id = ?", arguments: [id]) else { return }
            var content = try DatabaseJSON.decode(DraftContent.self, from: json)
            content.archived = messages
            try db.execute(sql: "UPDATE draft SET content_json = ? WHERE id = ?", arguments: [try DatabaseJSON.encode(content), id])
        }
    }

    /// The messages of the conversation a draft answers that are in the Inbox now.
    package func inboxMessages(answeredBy content: DraftContent, account: AccountID) async throws -> [MessageID] {
        try await read { db in
            try MessageID.fetchAll(db, sql: """
                SELECT m.id FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id JOIN message m ON m.id = mm.message_id
                WHERE b.account_id = ?1 AND b.role = 'inbox' AND m.detached_at IS NULL AND (m.thread_id = ?2 OR m.rfc_message_id = ?3) ORDER BY m.id
                """, arguments: [account, content.threadID, content.inReplyTo])
        }
    }

    package func setDraftOpen(_ id: DraftID, _ isOpen: Bool) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE draft SET is_open = ? WHERE id = ?", arguments: [isOpen, id])
        }
    }

    /// Copies a file into the draft's directory.
    package func addDraftAttachment(_ source: DraftFile, to id: DraftID) async throws {
        guard let directory = try await read({ db in
            try String.fetchOne(db, sql: "SELECT directory FROM draft WHERE id = ? AND is_finished = 0", arguments: [id])
        }) else { throw StoreError.draftNotFound }
        let folder = "\(directory)/\(UUID().uuidString)"
        let path = "\(folder)/\(Self.safeFilename(source.filename))"
        let url = fileURL(path)
        do {
            try FileManager.default.createDirectory(at: fileURL(folder), withIntermediateDirectories: true)
            switch source.content {
            case let .file(original): try FileManager.default.copyItem(at: original, to: url)
            case let .data(data): try data.write(to: url)
            }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            try await write { db in
                try db.execute(sql: """
                    INSERT INTO draft_attachment (draft_id, filename, mime, size, path) VALUES (?, ?, ?, ?, ?)
                    """, arguments: [id, source.filename, source.mimeType, size, path])
                if source.isEdit {
                    try db.execute(sql: "UPDATE draft SET \(Self.edited) WHERE id = ?", arguments: [Date().databaseMillis, id])
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: fileURL(folder))
            throw error
        }
    }

    package func removeDraftAttachment(_ attachment: Int64, from id: DraftID) async throws {
        try await write { db in
            guard let path = try String.fetchOne(db, sql: "SELECT path FROM draft_attachment WHERE id = ? AND draft_id = ?",
                                                 arguments: [attachment, id]) else { return }
            try db.execute(sql: "INSERT INTO file_garbage (directory) VALUES (?)",
                           arguments: [(path as NSString).deletingLastPathComponent])
            try db.execute(sql: "DELETE FROM draft_attachment WHERE id = ?", arguments: [attachment])
            try db.execute(sql: "UPDATE draft SET \(Self.edited) WHERE id = ?", arguments: [Date().databaseMillis, id])
        }
    }

    /// The window is closed. A draft without edits disappears (the server has the same one), one with edits
    /// waits to be saved to the server.
    package func closeDraft(_ id: DraftID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE draft SET is_open = 0 WHERE id = ?", arguments: [id])
            try Self.dropUneditedDrafts(db, where: "id = ?", [id])
        }
    }

    private static func dropUneditedDrafts(_ db: Database, where condition: String, _ arguments: StatementArguments) throws {
        try db.execute(sql: """
            DELETE FROM draft WHERE \(condition) AND is_open = 0 AND is_dirty = 0 AND is_finished = 0
              AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.draft_id = draft.id)
              AND NOT EXISTS (SELECT 1 FROM scheduled_item s WHERE s.draft_id = draft.id)
            """, arguments: arguments)
    }

    /// The draft is no longer needed. If the server has a version of it, the row stays until that is deleted. A
    /// message that is already being sent is not discarded: false.
    @discardableResult
    package func finishDraft(_ id: DraftID) async throws -> Bool {
        try await write { db in
            guard try !Self.isLeaving(db, id) else { return false }
            try Self.dropReminder(db, ofOutgoing: id)
            try Self.finish(db, id)
            return true
        }
    }

    private static func isLeaving(_ db: Database, _ id: DraftID) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM outbox WHERE draft_id = ? AND state IN ('sending', 'unknown'))",
                          arguments: [id]) ?? false
    }

    private static func finish(_ db: Database, _ id: DraftID) throws {
        try db.execute(sql: "DELETE FROM outbox WHERE draft_id = ?", arguments: [id])
        try db.execute(sql: "UPDATE draft SET is_finished = 1, is_open = 0 WHERE id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM scheduled_item WHERE draft_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM draft WHERE id = ? AND remote_id IS NULL", arguments: [id])
    }

    // MARK: - Sending

    /// Where the built message is. The directory is created.
    package func outgoingFile(for id: DraftID) async throws -> (url: URL, path: String) {
        guard let directory = try await read({ db in
            try String.fetchOne(db, sql: "SELECT directory FROM draft WHERE id = ? AND is_finished = 0", arguments: [id])
        }) else { throw StoreError.draftNotFound }
        try FileManager.default.createDirectory(at: fileURL(directory), withIntermediateDirectories: true)
        // The name is always new: sending may still be reading the previous build.
        let path = "\(directory)/outgoing-\(UUID().uuidString).eml"
        return (fileURL(path), path)
    }

    /// Puts a built message in the queue. From this moment it survives quitting the app.
    package func enqueueDraft(_ id: DraftID, rfc822Path: String, rfcMessageID: String, sendAfter: Date, isScheduled: Bool = false) async throws {
        try await write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT account_id, content_json FROM draft WHERE id = ? AND is_finished = 0",
                                             arguments: [id]) else { throw StoreError.draftNotFound }
            // From now on it waits here and not in the schedule. In one step: a closed draft that is in neither is dropped as
            // soon as it is saved to the server.
            try db.execute(sql: "DELETE FROM scheduled_item WHERE draft_id = ?", arguments: [id])
            if isScheduled, db.changesCount == 0 { return }
            // A second press of "Send" must not create a second message.
            try db.execute(sql: "DELETE FROM outbox WHERE draft_id = ? AND state IN ('failed', 'unconfirmed')", arguments: [id])
            guard try !(Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM outbox WHERE draft_id = ?)", arguments: [id]) ?? false)
            else { return }
            let content = try DatabaseJSON.decode(DraftContent.self, from: row["content_json"])
            let account: AccountID = row["account_id"]
            try db.execute(sql: """
                INSERT INTO outbox (account_id, draft_id, rfc822_path, rfc_message_id, thread_remote_id, state, send_after, created_at)
                VALUES (?, ?, ?, ?, ?, 'queued', ?, ?)
                """, arguments: [account, id, rfc822Path, rfcMessageID,
                                 try Self.remoteThread(db, content.threadID, account: account), sendAfter.databaseMillis, Date().databaseMillis])
            // The edits stay unsaved to the server until the message is sent: if it is refused, the draft is
            // not lost.
            try db.execute(sql: "UPDATE draft SET is_open = 0, is_dirty = 1 WHERE id = ?", arguments: [id])
        }
    }

    private static func remoteThread(_ db: Database, _ id: ThreadID?, account: AccountID) throws -> String? {
        guard let id else { return nil }
        return try String.fetchOne(db, sql: "SELECT remote_id FROM thread WHERE id = ? AND account_id = ?", arguments: [id, account])
    }

    /// Returns a message from the queue to drafts. false means it is already being sent or has been sent.
    package func cancelOutgoing(_ id: DraftID) async throws -> Bool {
        try await write { db in
            // Taking back a repeat does not undo the first attempt.
            try db.execute(sql: "UPDATE outbox SET state = 'unconfirmed' WHERE draft_id = ? AND state = 'queued' AND error IS NOT NULL",
                           arguments: [id])
            if db.changesCount == 1 { return true }
            try Self.dropReminder(db, ofOutgoing: id)
            try db.execute(sql: "DELETE FROM outbox WHERE draft_id = ? AND state IN ('queued', 'failed')", arguments: [id])
            return db.changesCount == 1
        }
    }

    /// Don't wait for the undo time to end (quitting the app).
    package func sendOutgoingNow(account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE outbox SET send_after = 0 WHERE account_id = ? AND state = 'queued'", arguments: [account])
        }
    }

    /// The message definitely was not sent, through no fault of its own: the attempt does not count.
    package func requeueOutgoing(_ id: DraftID, withoutThread: Bool = false) async throws {
        try await write { db in
            try db.execute(sql: """
                UPDATE outbox SET state = 'queued', attempts = MAX(0, attempts - 1),
                    thread_remote_id = CASE WHEN ? THEN NULL ELSE thread_remote_id END WHERE draft_id = ?
                """, arguments: [withoutThread, id])
        }
    }

    /// The message was not sent: back to the queue, the attempt counts. `date` is when to try again, nil means now.
    package func retryOutgoing(_ id: DraftID, at date: Date? = nil) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE outbox SET state = 'queued', send_after = COALESCE(?, send_after) WHERE draft_id = ?",
                           arguments: [date?.databaseMillis, id])
        }
    }

    /// The check found nothing, and that proves nothing.
    package func markOutgoingUnconfirmed(_ id: DraftID, message: String) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE outbox SET state = 'unconfirmed', error = ? WHERE draft_id = ?", arguments: [message, id])
        }
    }

    /// The user's decision to repeat an unconfirmed message: the same bytes with the same Message-ID, so the
    /// recipient's server can recognize a repeat. false if there is no such message or it was edited since.
    package func resendUnconfirmed(_ id: DraftID, sendAfter: Date) async throws -> Bool {
        try await write { db in
            try db.execute(sql: """
                UPDATE outbox SET state = 'queued', attempts = 0, send_after = ? WHERE draft_id = ? AND state = 'unconfirmed'
                  AND created_at >= (SELECT updated_at FROM draft WHERE id = outbox.draft_id)
                """, arguments: [sendAfter.databaseMillis, id])
            guard db.changesCount == 1 else { return false }
            try db.execute(sql: "UPDATE draft SET is_open = 0 WHERE id = ?", arguments: [id])
            return true
        }
    }

    /// The unconfirmed message exactly as it was transmitted. nil if there is no such message.
    package func unconfirmedOutgoing(_ id: DraftID) async throws -> OutboxItem? {
        let files = filesDirectory
        return try await read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM outbox WHERE draft_id = ? AND state = 'unconfirmed'", arguments: [id])
                .map { OutboxItem($0, files: files) }
        }
    }

    /// The user's decision that an unconfirmed message was sent. false if there is no such message.
    package func confirmOutgoing(_ id: DraftID) async throws -> Bool {
        try await write { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM outbox WHERE draft_id = ? AND state = 'unconfirmed')",
                                    arguments: [id]) ?? false else { return false }
            try Self.complete(db, id)
            return true
        }
    }

    package func markOutgoingUnknown(_ id: DraftID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE outbox SET state = 'unknown', attempted_at = ? WHERE draft_id = ?",
                           arguments: [Date().databaseMillis, id])
        }
    }

    package func failOutgoing(_ id: DraftID, message: String) async throws {
        try await write { db in
            // The failure of a repeat says nothing about the first attempt.
            try db.execute(sql: """
                UPDATE outbox SET state = CASE WHEN error IS NULL THEN 'failed' ELSE 'unconfirmed' END, error = ? WHERE draft_id = ?
                """, arguments: [message, id])
        }
    }

    package func completeOutgoing(_ id: DraftID) async throws {
        try await write { db in try Self.complete(db, id) }
    }

    /// The message was sent, but its copy may not be in Sent yet. For the user it is gone; the built message stays on
    /// disk until `sentCopySaved`.
    package func acceptOutgoing(_ id: DraftID) async throws {
        try await write { db in
            try Self.rememberRecipients(db, id)
            try db.execute(sql: "UPDATE outbox SET state = 'accepted', attempts = 0, send_after = ?, error = NULL WHERE draft_id = ?",
                           arguments: [Date().databaseMillis, id])
            try db.execute(sql: "UPDATE draft SET is_finished = 1, is_open = 0 WHERE id = ?", arguments: [id])
        }
    }

    package func sentCopySaved(_ id: DraftID) async throws {
        try await write { db in try Self.finish(db, id) }
    }

    package func postponeSentCopy(_ id: DraftID, until date: Date) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE outbox SET attempts = attempts + 1, send_after = ? WHERE draft_id = ? AND state = 'accepted'",
                           arguments: [date.databaseMillis, id])
        }
    }

    private static func complete(_ db: Database, _ id: DraftID) throws {
        try rememberRecipients(db, id)
        try finish(db, id)
    }

    private static func rememberRecipients(_ db: Database, _ id: DraftID) throws {
        if let row = try Row.fetchOne(db, sql: "SELECT account_id, content_json FROM draft WHERE id = ?", arguments: [id]) {
            let content = try DatabaseJSON.decode(DraftContent.self, from: row["content_json"])
            try rememberWrittenTo(content.to, account: row["account_id"], in: db)
        }
    }

    // MARK: - Saving to the server

    /// The server has saved the draft. One that is closed and unchanged since then is no longer needed here.
    package func draftPushed(_ id: DraftID, remoteID: RemoteMessageID, revision: Int64) async throws {
        try await write { db in
            try db.execute(sql: """
                UPDATE draft SET remote_id = ?, is_dirty = CASE WHEN revision = ? THEN 0 ELSE is_dirty END WHERE id = ?
                """, arguments: [remoteID.rawValue, revision, id])
            try Self.dropUneditedDrafts(db, where: "id = ?", [id])
        }
    }

    package func draftPushFailed(_ id: DraftID, message: String, revision: Int64) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE draft SET push_error = ? WHERE id = ? AND revision = ?", arguments: [message, id, revision])
        }
    }

    package func remoteDraftDeleted(_ id: DraftID) async throws {
        try await write { db in
            // A copy for Sent may still be waiting: its file lives as long as the draft's row.
            try db.execute(sql: "UPDATE draft SET remote_id = NULL WHERE id = ? AND is_finished = 1", arguments: [id])
            try db.execute(sql: """
                DELETE FROM draft WHERE id = ? AND is_finished = 1 AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.draft_id = draft.id)
                """, arguments: [id])
        }
    }

    // MARK: - What to do next

    /// The next job. A message to be sent is marked as being sent at once: if the app crashes, its fate is
    /// found out first at launch.
    package func takeDraftWork(account: AccountID, verifyDelay: Duration) async throws -> DraftWork? {
        let files = filesDirectory
        return try await write { db in
            let now = Date()
            if let row = try Row.fetchOne(db, sql: """
                SELECT * FROM outbox WHERE account_id = ? AND state = 'queued' AND send_after <= ? ORDER BY send_after, id LIMIT 1
                """, arguments: [account, now.databaseMillis]) {
                let attempt = (row["attempts"] as Int) + 1
                try db.execute(sql: "UPDATE outbox SET state = 'sending', attempts = ?, attempted_at = ? WHERE id = ?",
                               arguments: [attempt, now.databaseMillis, row["id"] as Int64])
                var item = OutboxItem(row, files: files)
                item.attempt = attempt
                return .send(item)
            }
            if let row = try Row.fetchOne(db, sql: """
                SELECT * FROM outbox WHERE account_id = ? AND state = 'unknown' AND COALESCE(attempted_at, 0) <= ? ORDER BY id LIMIT 1
                """, arguments: [account, now.databaseMillis - verifyDelay.milliseconds]) {
                return .verify(OutboxItem(row, files: files))
            }
            if let row = try Row.fetchOne(db, sql: """
                SELECT id, remote_id FROM draft WHERE account_id = ? AND is_finished = 1 AND remote_id IS NOT NULL ORDER BY id LIMIT 1
                """, arguments: [account]) {
                return .deleteRemote(row["id"], RemoteMessageID(row["remote_id"] as String))
            }
            if let row = try Row.fetchOne(db, sql: """
                SELECT id, remote_id, revision FROM draft d WHERE account_id = ? AND is_finished = 0 AND is_open = 0 AND is_dirty = 1
                  AND push_error IS NULL AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.draft_id = d.id) ORDER BY id LIMIT 1
                """, arguments: [account]),
                let draft = try DraftItem.fetch(db, where: "d.id = ?", [row["id"] as DraftID], files: files).first {
                return .push(draft, replacing: (row["remote_id"] as String?).map { RemoteMessageID($0) },
                             thread: try Self.remoteThread(db, draft.content.threadID, account: account).map { RemoteThreadID($0) }, revision: row["revision"])
            }
            // Last: a copy that cannot be saved must not hold up anything else.
            return try Row.fetchOne(db, sql: """
                SELECT * FROM outbox WHERE account_id = ? AND state = 'accepted' AND send_after <= ? ORDER BY send_after, id LIMIT 1
                """, arguments: [account, now.databaseMillis]).map { .saveSentCopy(OutboxItem($0, files: files)) }
        }
    }

    /// When the next deferred job appears. nil means there are none.
    package func nextDraftWorkDate(account: AccountID, verifyDelay: Duration) async throws -> Date? {
        try await read { db in
            try Int64.fetchOne(db, sql: """
                SELECT MIN(CASE state WHEN 'unknown' THEN COALESCE(attempted_at, 0) + ? ELSE send_after END)
                FROM outbox WHERE account_id = ? AND state IN ('queued', 'unknown', 'accepted')
                """, arguments: [verifyDelay.milliseconds, account]).map(Date.init(databaseMillis:))
        }
    }

    /// After launch: there are no windows yet, and the outcome of an interrupted send is unknown.
    static func recoverDrafts(_ db: Database, account: AccountID) throws {
        try db.execute(sql: "UPDATE outbox SET state = 'unknown' WHERE account_id = ? AND state = 'sending'", arguments: [account])
    }

    /// The previous launch may have left drafts "open". Call once, while there are no windows.
    package func closeAllDrafts(account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE draft SET is_open = 0 WHERE account_id = ?", arguments: [account])
            try Self.dropUneditedDrafts(db, where: "account_id = ?", [account])
        }
    }
}

/// A file being attached to a draft.
package struct DraftFile: Sendable {
    package enum Content: Sendable { case file(URL), data(Data) }
    package var filename: String
    package var mimeType: String
    package var content: Content
    /// false means the attachment came with the original message, the user changed nothing.
    package var isEdit: Bool
    package init(filename: String, mimeType: String, content: Content, isEdit: Bool) {
        self.filename = filename; self.mimeType = mimeType; self.content = content; self.isEdit = isEdit
    }
}

extension OutboxItem {
    /// - Parameter row: a whole row of outbox.
    init(_ row: Row, files: URL) {
        self.init(draftID: row["draft_id"], rfc822URL: files.appending(path: row["rfc822_path"] as String),
                  rfcMessageID: row["rfc_message_id"], thread: (row["thread_remote_id"] as String?).map { RemoteThreadID($0) },
                  attempt: row["attempts"])
    }
}

extension DraftItem {
    static func fetch(_ db: Database, where condition: String, _ arguments: StatementArguments, files: URL) throws -> [DraftItem] {
        try Row.fetchAll(db, sql: """
            SELECT d.id, d.content_json, d.push_error, d.is_open, d.updated_at, o.state, o.send_after, o.error
            FROM draft d LEFT JOIN outbox o ON o.draft_id = d.id WHERE \(condition) ORDER BY d.updated_at DESC, d.id DESC
            """, arguments: arguments).map { row in
            let id: DraftID = row["id"]
            let attachments = try Row.fetchAll(db, sql: "SELECT * FROM draft_attachment WHERE draft_id = ? ORDER BY id",
                                               arguments: [id]).map { row in
                DraftAttachment(id: row["id"], filename: row["filename"], mimeType: row["mime"], size: row["size"],
                                fileURL: files.appending(path: row["path"] as String))
            }
            let outgoing: String? = row["state"]
            let state: State = switch outgoing {
            case "queued": .queued(at: Date(databaseMillis: row["send_after"] ?? 0))
            case "sending": .sending
            case "unknown": .checking
            case "failed", "unconfirmed": .failed(row["error"] ?? "")
            default: .editing(problem: row["push_error"])
            }
            return DraftItem(id: id, content: try DatabaseJSON.decode(DraftContent.self, from: row["content_json"]),
                             attachments: attachments, state: state,
                             mayHaveBeenSent: outgoing == "unconfirmed", isOpen: row["is_open"],
                             updatedAt: Date(databaseMillis: row["updated_at"]))
        }
    }
}

extension Duration {
    var milliseconds: Int64 { components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000 }
}
