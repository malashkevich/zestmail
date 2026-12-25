import Foundation
import GRDB
import ZestCore

/// Mail logic inside a single write transaction.
///
/// **Two states of a message.** `message` and `message_mailbox` are what the user sees. While a message has
/// unfinished actions, `server_state` sits next to them: what is known from the server, and the visible state
/// always equals "server + actions in order". Server data changes only `server_state`, so a late response
/// cannot undo the user's action, and a rollback is just a recomputation without the undone action.
///
/// **Counters.** If the server provides them, `server_unread` refers to the server state, and what is shown is
/// `server_unread + Σ(visible − confirmed)` over the messages with actions, where confirmed is the server state
/// plus the actions the server has already performed. Otherwise they are counted from the loaded messages.
///
/// **Moves in folder mode.** A server id lives within a folder. For a message to keep its MessageID, body and
/// actions, the new id is stitched to the previous row by Message-ID. Three cases:
/// 1. The removal came first, then the appearance: the row is "detached" (`detached_at`), and the new header
///    picks it up.
/// 2. The appearance came first, then the removal: the new row is marked as a twin (`twin_of`), and they merge
///    on removal. Two live messages can also share a Message-ID (a message to oneself, a copy), so the mark
///    lives only until the next synchronization of the old folder: if the message survived it, it is a copy
///    (`separateTwins`).
/// 3. We moved the message ourselves: the header from the target folder picks up the row with this action.
struct MailTransaction {
    let db: Database
    let account: AccountID
    let rules: ActionRules
    let serverThreads: Bool
    let now: Int64
    private let index: FullTextIndex
    private let mailboxIDs: [String: MailboxID]
    /// The owner's address in lowercase.
    private let owner: String
    private var touchedMailboxes: Set<MailboxID> = []
    private var touchedThreads: Set<ThreadID> = []

    /// How long after appearing a twin still counts as the trace of a move rather than an independent copy.
    static let twinWindow: Int64 = 10 * 60 * 1000

    init(_ db: Database, account: AccountID, normalize: @escaping Store.TextNormalizer) throws {
        index = FullTextIndex(db: db, normalize: normalize)
        self.db = db
        self.account = account
        guard let row = try Row.fetchOne(db, sql: "SELECT container_kind, server_threads, email FROM account WHERE id = ?",
                                         arguments: [account]) else { throw StoreError.accountNotFound }
        var ids: [String: MailboxID] = [:]
        var roles: [MailboxRole: MailboxID] = [:]
        for mailbox in try Row.fetchAll(db, sql: """
            SELECT id, remote_id, role FROM mailbox WHERE account_id = ? ORDER BY position DESC
            """, arguments: [account]) {
            ids[mailbox["remote_id"]] = mailbox["id"]
            if let role = (mailbox["role"] as String?).flatMap(MailboxRole.init(rawValue:)) { roles[role] = mailbox["id"] }
        }
        mailboxIDs = ids
        rules = ActionRules(kind: ContainerKind(rawValue: row["container_kind"]) ?? .folders, roles: roles)
        serverThreads = row["server_threads"]
        owner = Store.addressKey(row["email"])
        now = Date().databaseMillis
    }

    /// Finishes the transaction: recomputes the affected threads and counters.
    func finish() throws {
        try updateThreads()
        try updateCounts()
    }

    // MARK: - Message row

    struct Record {
        var id: MessageID
        var remoteID: String?
        var threadID: ThreadID?
        var date: Int64
        /// The visible state.
        var state: MessageState
        var bodyState: BodyState
        var isDetached: Bool
        var discoveredAt: Int64
    }

    /// nil also for a message of another account: its server id means something else on this account's server.
    func record(_ id: MessageID) throws -> Record? { try record(where: "id = ? AND account_id = ?", [id, account]) }

    func record(remoteID: String) throws -> Record? {
        try record(where: "account_id = ? AND remote_id = ?", [account, remoteID])
    }

    private func record(where condition: String, _ arguments: StatementArguments) throws -> Record? {
        let statement = try db.cachedStatement(sql: """
            SELECT id, remote_id, thread_id, date, is_read, is_flagged, body_state, detached_at, discovered_at
            FROM message WHERE \(condition) LIMIT 1
            """)
        guard let row = try Row.fetchOne(statement, arguments: arguments) else { return nil }
        let id: MessageID = row["id"]
        let detachedAt: Int64? = row["detached_at"]
        return Record(id: id, remoteID: row["remote_id"], threadID: row["thread_id"], date: row["date"],
                      state: MessageState(isRead: row["is_read"], isFlagged: row["is_flagged"],
                                          mailboxes: try mailboxes(of: id)),
                      bodyState: BodyState(rawValue: row["body_state"]) ?? .none, isDetached: detachedAt != nil,
                      discoveredAt: row["discovered_at"])
    }

    func records(where condition: String, _ arguments: StatementArguments) throws -> [Record] {
        let ids = try MessageID.fetchAll(db.cachedStatement(sql: "SELECT id FROM message WHERE \(condition)"),
                                         arguments: arguments)
        return try ids.compactMap { try record($0) }
    }

    private func mailboxes(of id: MessageID) throws -> Set<MailboxID> {
        try MailboxID.fetchSet(db.cachedStatement(sql: "SELECT mailbox_id FROM message_mailbox WHERE message_id = ?"),
                               arguments: [id])
    }

    // MARK: - Server state and actions

    struct Action {
        var id: ActionID
        var action: MessageAction
        var state: ActionState
        var attempts: Int
        /// The server may have performed this already.
        var mayHaveRun: Bool { state != .queued || attempts > 0 }
    }

    /// The message's actions, except the refused ones, in order.
    func actions(of id: MessageID) throws -> [Action] {
        try Row.fetchAll(db.cachedStatement(sql: """
            SELECT id, mutation_json, state, attempts FROM pending_action
            WHERE message_id = ? AND state <> 'failed' ORDER BY id
            """), arguments: [id]).map { row in
            Action(id: row["id"], action: try DatabaseJSON.decode(MessageAction.self, from: row["mutation_json"]),
                   state: ActionState(rawValue: row["state"]) ?? .queued, attempts: row["attempts"])
        }
    }

    /// The message is to be deleted for good: it is not shown anywhere and nothing else can be done to it.
    func isCondemned(_ id: MessageID) throws -> Bool {
        try actions(of: id).contains { $0.action == .deletePermanently }
    }

    /// Applies the action and queues it.
    /// - Returns: whether something was added to the queue, and what has changed (nil: nothing).
    mutating func enqueue(_ action: MessageAction, on id: MessageID) throws -> (hasWork: Bool, change: MessageChange?) {
        guard let record = try self.record(id), !record.isDetached else { return (false, nil) }
        let existing = try actions(of: id)
        let queued = existing.filter { !$0.mayHaveRun }
        let sent = existing.filter(\.mayHaveRun)
        let server = try serverState(of: id) ?? record.state
        let base = rules.replay(sent.map(\.action), over: server)
        let (keep, addNew) = rules.collapse(queued.map(\.action), adding: action, base: base)

        try saveServerState(server, of: id)
        for (index, item) in queued.enumerated() where !keep.contains(index) {
            try db.execute(sql: "DELETE FROM pending_action WHERE id = ?", arguments: [item.id])
        }
        if addNew {
            // A mark whose sending failed is replaced by a new one of the same kind in any case: whether or not the
            // server performed it, the last one sets the outcome.
            for item in sent where item.state == .queued && action.supersedesFlag(item.action) {
                try db.execute(sql: "DELETE FROM pending_action WHERE id = ?", arguments: [item.id])
            }
            try db.execute(sql: """
                INSERT INTO pending_action (account_id, message_id, mutation_json, created_at) VALUES (?, ?, ?, ?)
                """, arguments: [account, id, try DatabaseJSON.encode(action), now])
        }
        if action == .deletePermanently {
            // Unlike in `detach`, the server id stays: the action needs it.
            try db.execute(sql: "UPDATE message SET detached_at = ? WHERE id = ?", arguments: [now, id])
            try hide(record)
            return (addNew, nil)
        }
        try recompute(record)
        switch action {
        case let .setRead(value):
            return (addNew, value == record.state.isRead ? nil : MessageChange(id: id, wasRead: !value))
        case let .setFlagged(value):
            return (addNew, value == record.state.isFlagged ? nil : MessageChange(id: id, wasFlagged: !value))
        default: break
        }
        guard action.isLocation || action.isLabel, let after = try self.record(id)?.state.mailboxes,
              after != record.state.mailboxes else { return (addNew, nil) }
        return (addNew, MessageChange(id: id, before: record.state.mailboxes, after: after))
    }

    /// The server refused to delete the message: it is shown again.
    mutating func revealed(_ record: Record) throws -> Record {
        guard record.isDetached, record.remoteID != nil, try !isCondemned(record.id) else { return record }
        try db.execute(sql: "UPDATE message SET detached_at = NULL WHERE id = ?", arguments: [record.id])
        if let thread = record.threadID { touchedThreads.insert(thread) }
        var record = record
        record.isDetached = false
        return record
    }

    /// nil means the message has no unfinished actions, and the visible state is the server state.
    func serverState(of id: MessageID) throws -> MessageState? {
        try String.fetchOne(db.cachedStatement(sql: "SELECT state_json FROM server_state WHERE message_id = ?"),
                            arguments: [id])
            .map { try DatabaseJSON.decode(MessageState.self, from: $0) }
    }

    func saveServerState(_ state: MessageState, of id: MessageID) throws {
        try db.execute(sql: """
            INSERT INTO server_state (message_id, state_json) VALUES (?, ?)
            ON CONFLICT (message_id) DO UPDATE SET state_json = excluded.state_json
            """, arguments: [id, try DatabaseJSON.encode(state)])
    }

    /// What the message should be like on the server now: the known state plus the performed actions, even if
    /// the server's last response was assembled before them. The server's counters refer to this state.
    private func acknowledged(_ server: MessageState, _ actions: [Action]) -> MessageState {
        rules.replay(actions.filter { $0.state == .confirmed }.map(\.action), over: server)
    }

    /// New information arrived about a message that has actions.
    private mutating func receiveServerState(_ new: MessageState, insteadOf old: MessageState, of id: MessageID) throws {
        guard old != new else { return }
        let actions = try actions(of: id)
        try shiftServerCounts(from: acknowledged(old, actions), to: acknowledged(new, actions))
        try saveServerState(new, of: id)
    }

    /// The server performed the action (in the database it is not yet marked `confirmed`). Returns the server
    /// state before and after.
    mutating func acknowledge(_ action: MessageAction, of id: MessageID) throws -> (old: MessageState, new: MessageState)? {
        guard let old = try serverState(of: id) else { return nil }
        let before = acknowledged(old, try actions(of: id))
        try shiftServerCounts(from: before, to: rules.apply(action, to: before))
        let new = rules.apply(action, to: old)
        try saveServerState(new, of: id)
        return (old, new)
    }

    /// The shown counters don't change from this: the difference between visible and confirmed shrank by as
    /// much as the server's number shifted.
    private mutating func shiftServerCounts(from old: MessageState, to new: MessageState) throws {
        for mailbox in old.mailboxes.union(new.mailboxes) {
            let total = (new.mailboxes.contains(mailbox) ? 1 : 0) - (old.mailboxes.contains(mailbox) ? 1 : 0)
            let unread = (new.mailboxes.contains(mailbox) && !new.isRead ? 1 : 0)
                - (old.mailboxes.contains(mailbox) && !old.isRead ? 1 : 0)
            guard total != 0 || unread != 0 else { continue }
            try db.execute(sql: """
                UPDATE mailbox SET server_unread = MAX(0, server_unread + ?), server_total = MAX(0, server_total + ?)
                WHERE id = ?
                """, arguments: [unread, total, mailbox])
            touchedMailboxes.insert(mailbox)
        }
    }

    /// Brings the visible state to "server + actions". Without actions `server_state` is no longer needed.
    mutating func recompute(_ record: Record) throws {
        guard let server = try serverState(of: record.id) else { return }
        let actions = try actions(of: record.id)
        if !record.isDetached {
            try show(rules.replay(actions.map(\.action), over: server), for: record)
        }
        if actions.isEmpty {
            try db.execute(sql: "DELETE FROM server_state WHERE message_id = ?", arguments: [record.id])
            touchedMailboxes.formUnion(server.mailboxes)
        }
    }

    /// Writes the visible state, changing only what differs: an extra write would wake up the observers.
    mutating func show(_ state: MessageState, for record: Record) throws {
        let old = record.state
        if old.isRead != state.isRead || old.isFlagged != state.isFlagged {
            try db.execute(sql: "UPDATE message SET is_read = ?, is_flagged = ? WHERE id = ?",
                           arguments: [state.isRead, state.isFlagged, record.id])
        }
        for mailbox in old.mailboxes.subtracting(state.mailboxes) {
            try db.execute(sql: "DELETE FROM message_mailbox WHERE message_id = ? AND mailbox_id = ?",
                           arguments: [record.id, mailbox])
        }
        for mailbox in state.mailboxes.subtracting(old.mailboxes) {
            try insertMembership(record.id, mailbox, date: record.date, isRead: state.isRead)
        }
        if old.isRead != state.isRead {
            try db.execute(sql: "UPDATE message_mailbox SET is_unread = ? WHERE message_id = ? AND is_unread <> ?",
                           arguments: [!state.isRead, record.id, !state.isRead])
            touchedMailboxes.formUnion(old.mailboxes)
        }
        touchedMailboxes.formUnion(old.mailboxes.symmetricDifference(state.mailboxes))
    }

    /// The container may have been deleted while the action was waiting in the queue, so insert only into an
    /// existing one.
    private func insertMembership(_ message: MessageID, _ mailbox: MailboxID, date: Int64, isRead: Bool) throws {
        try db.cachedStatement(sql: """
            INSERT INTO message_mailbox (message_id, mailbox_id, date, is_unread)
            SELECT ?, id, ?, ? FROM mailbox WHERE id = ?
            """).execute(arguments: [message, date, !isRead, mailbox])
    }

    mutating func touchAllMailboxes() throws {
        touchedMailboxes.formUnion(try MailboxID.fetchAll(db, sql: "SELECT id FROM mailbox WHERE account_id = ?",
                                                          arguments: [account]))
    }

    // MARK: - Header from the server

    enum Source { case changes, page }

    /// Inserts or updates a message. Returns the id of the new row; nil means the message was already there or
    /// this id was retired long ago.
    @discardableResult
    mutating func upsert(_ header: RemoteHeader, source: Source) throws -> MessageID? {
        let remoteID = header.id.rawValue
        let server = MessageState(isRead: header.isRead, isFlagged: header.isFlagged,
                                  mailboxes: Set(header.mailboxes.compactMap { mailboxIDs[$0.rawValue] }))
        var existing = try record(remoteID: remoteID)
        if existing == nil, rules.kind == .folders {
            if try isRetired(remoteID) { return nil }
            existing = try adoptable(for: header, mailboxes: server.mailboxes)
            if var record = existing {
                if let old = record.remoteID { try retire(old) }
                let isCondemned = try self.isCondemned(record.id)
                try db.execute(sql: """
                    UPDATE message SET remote_id = ?, detached_at = ?, unresolved_at = NULL, twin_of = NULL WHERE id = ?
                    """, arguments: [remoteID, isCondemned ? now : nil, record.id])
                if record.isDetached, let thread = record.threadID { touchedThreads.insert(thread) }
                record.remoteID = remoteID
                record.isDetached = isCondemned
                existing = record
            }
        }
        guard var record = existing else { return try insert(header, state: server, source: source) }

        try updateMetadata(header, of: record)
        if let list = header.list { try Store.saveListHeaders(list, message: record.id, account: account, db) }
        record.date = header.date.databaseMillis
        if let known = try serverState(of: record.id) {
            try receiveServerState(server, insteadOf: known, of: record.id)
            try recompute(record)
        } else {
            try show(server, for: record)
        }
        return nil
    }

    private mutating func insert(_ header: RemoteHeader, state: MessageState, source: Source) throws -> MessageID {
        let date = header.date.databaseMillis
        var twin: MessageID?
        if source == .changes, rules.kind == .folders, let rfc = header.rfcMessageID {
            twin = try MessageID.fetchOne(db, sql: """
                SELECT id FROM message WHERE account_id = ? AND rfc_message_id = ? AND remote_id IS NOT NULL
                AND detached_at IS NULL ORDER BY id LIMIT 1
                """, arguments: [account, rfc])
        }
        let (thread, isNewThread) = try resolveThread(for: header, date: date)
        try db.cachedStatement(sql: """
            INSERT INTO message (account_id, remote_id, thread_id, rfc_message_id, in_reply_to, refs, from_json, to_json,
                cc_json, subject, preview, date, size, is_read, is_flagged, is_answered, is_draft, has_attachments,
                discovered_at, twin_of)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [
                account, header.id.rawValue, thread, header.rfcMessageID, header.inReplyTo,
                try DatabaseJSON.encode(header.references), try DatabaseJSON.encode(header.from),
                try DatabaseJSON.encode(header.to), try DatabaseJSON.encode(header.cc), header.subject, header.preview,
                date, header.size, header.isRead, header.isFlagged, header.isAnswered, header.isDraft,
                header.hasAttachments, now, twin,
            ])
        let id = MessageID(rawValue: db.lastInsertedRowID)
        for mailbox in state.mailboxes { try insertMembership(id, mailbox, date: date, isRead: state.isRead) }
        if let list = header.list { try Store.saveListHeaders(list, message: id, account: account, db) }
        try index.insert(id, subject: header.subject, addresses: header.from + header.to + header.cc, preview: header.preview,
                         body: "")
        touchedMailboxes.formUnion(state.mailboxes)
        if !header.isDraft, header.from.contains(where: { Store.addressKey($0.email) == owner })
            || (rules.roles[.sent].map(state.mailboxes.contains) ?? false) {
            try Store.rememberWrittenTo(header.to, account: account, in: db)
        }
        // A new thread of one message is already written correctly.
        if !isNewThread { touchedThreads.insert(thread) }
        return id
    }

    private mutating func updateMetadata(_ header: RemoteHeader, of record: Record) throws {
        guard let old = try Row.fetchOne(db.cachedStatement(sql: """
            SELECT rfc_message_id, in_reply_to, refs, from_json, to_json, cc_json, subject, preview, date, size,
                   is_answered, is_draft, has_attachments
            FROM message WHERE id = ?
            """), arguments: [record.id]) else { return }
        let date = header.date.databaseMillis
        // If the body is already parsed, has_attachments is known exactly and the preview may have been taken
        // from the text: don't overwrite them with a guess from the header.
        let hasBody = record.bodyState == .loaded
        let oldPreview: String = old["preview"], oldAttachments: Bool = old["has_attachments"]
        let preview = hasBody && header.preview.isEmpty ? oldPreview : header.preview
        let hasAttachments = hasBody ? oldAttachments : header.hasAttachments

        let addresses = [try DatabaseJSON.encode(header.from), try DatabaseJSON.encode(header.to),
                         try DatabaseJSON.encode(header.cc)]
        let refs = try DatabaseJSON.encode(header.references)
        let oldAddresses: [String] = [old["from_json"], old["to_json"], old["cc_json"]]
        let textChanged = (old["subject"] as String) != header.subject || oldPreview != preview || oldAddresses != addresses
        let linksChanged = (old["rfc_message_id"] as String?) != header.rfcMessageID
            || (old["in_reply_to"] as String?) != header.inReplyTo || (old["refs"] as String) != refs
        let dateChanged = (old["date"] as Int64) != date
        let flagsChanged = (old["is_answered"] as Bool) != header.isAnswered || (old["is_draft"] as Bool) != header.isDraft
            || oldAttachments != hasAttachments || (old["size"] as Int?) != header.size
        if textChanged || linksChanged || dateChanged || flagsChanged {
            try db.execute(sql: """
                UPDATE message SET rfc_message_id = ?, in_reply_to = ?, refs = ?, from_json = ?, to_json = ?, cc_json = ?,
                    subject = ?, preview = ?, date = ?, size = ?, is_answered = ?, is_draft = ?, has_attachments = ?
                WHERE id = ?
                """, arguments: [header.rfcMessageID, header.inReplyTo, refs, addresses[0], addresses[1], addresses[2],
                                 header.subject, preview, date, header.size, header.isAnswered, header.isDraft,
                                 hasAttachments, record.id])
        }
        if textChanged {
            try index.update(record.id, subject: header.subject, addresses: header.from + header.to + header.cc,
                             preview: preview)
        }
        if dateChanged {
            try db.execute(sql: "UPDATE message_mailbox SET date = ? WHERE message_id = ?", arguments: [date, record.id])
        }

        let remoteThread = serverThreads ? header.threadID?.rawValue : nil
        let currentThread = try record.threadID.flatMap {
            try String.fetchOne(db.cachedStatement(sql: "SELECT remote_id FROM thread WHERE id = ?"), arguments: [$0])
        }
        if linksChanged || record.threadID == nil || (remoteThread != nil && remoteThread != currentThread) {
            let (thread, _) = try resolveThread(for: header, date: date)
            if thread != record.threadID {
                try db.execute(sql: "UPDATE message SET thread_id = ? WHERE id = ?", arguments: [thread, record.id])
                if let old = record.threadID { touchedThreads.insert(old) }
                touchedThreads.insert(thread)
            }
        }
        if dateChanged || textChanged, let thread = record.threadID { touchedThreads.insert(thread) }
    }

    // MARK: - Disappearance of a message

    /// The server id is no longer in the scope.
    mutating func remove(remoteID: String) throws {
        if let record = try record(remoteID: remoteID) {
            try remove(record)
        } else if rules.kind == .folders {
            // A page with this message may have been requested earlier and not have arrived yet.
            try retire(remoteID)
        }
    }

    /// - Parameter retiring: false means there will be no late pages with the old id, so there is no need to
    ///   remember it.
    mutating func remove(_ record: Record, retiring: Bool = true) throws {
        guard rules.kind == .folders else { return try delete(record) }
        if retiring, let remoteID = record.remoteID { try retire(remoteID) }
        if try actions(of: record.id).contains(where: { $0.action.isLocation && $0.mayHaveRun }) {
            // Most likely this is our own move: wait for the new id from the target folder.
            try markUnresolved(record.id)
        } else if try isCondemned(record.id) {
            try delete(record)
        } else if let twin = try twin(of: record) {
            try merge(twin, into: record)
        } else {
            try detach(record)
        }
    }

    func markUnresolved(_ id: MessageID) throws {
        try db.execute(sql: "UPDATE message SET remote_id = NULL, unresolved_at = ? WHERE id = ?", arguments: [now, id])
    }

    /// Removes the message from all lists but keeps it for now: it may turn up in another folder.
    mutating func detach(_ record: Record) throws {
        try db.execute(sql: "UPDATE message SET remote_id = NULL, unresolved_at = NULL, detached_at = ? WHERE id = ?",
                       arguments: [now, record.id])
        try hide(record)
    }

    private mutating func hide(_ record: Record) throws {
        try db.execute(sql: "DELETE FROM message_mailbox WHERE message_id = ?", arguments: [record.id])
        touchedMailboxes.formUnion(record.state.mailboxes)
        if let thread = record.threadID { touchedThreads.insert(thread) }
    }

    /// Deletes the row; nested records, the index and files go by cascade and triggers.
    mutating func delete(_ record: Record) throws {
        touchedMailboxes.formUnion(record.state.mailboxes)
        if let thread = record.threadID { touchedThreads.insert(thread) }
        try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [record.id])
    }

    // MARK: - Stitching moves

    private func isRetired(_ remoteID: String) throws -> Bool {
        try Bool.fetchOne(db.cachedStatement(sql: """
            SELECT EXISTS(SELECT 1 FROM retired_remote_id WHERE account_id = ? AND remote_id = ?)
            """), arguments: [account, remoteID]) ?? false
    }

    func retire(_ remoteID: String) throws {
        try db.execute(sql: """
            INSERT INTO retired_remote_id (account_id, remote_id, retired_at) VALUES (?, ?, ?)
            ON CONFLICT (account_id, remote_id) DO UPDATE SET retired_at = excluded.retired_at
            """, arguments: [account, remoteID, now])
    }

    /// The previous row of this message, if a header with an unknown id is the trace of a move.
    private func adoptable(for header: RemoteHeader, mailboxes: Set<MailboxID>) throws -> Record? {
        guard let rfc = header.rfcMessageID else { return nil }
        let candidates = try records(where: "account_id = ? AND rfc_message_id = ?", [account, rfc])
        // First, what we moved into this very folder.
        // A condemned row is detached too, but it stands only for its own message: any other one with the same
        // Message-ID is a copy that must not be deleted with it.
        let condemned = Set(try candidates.filter { try $0.isDetached && isCondemned($0.id) }.map(\.id))
        for record in candidates where !record.isDetached || condemned.contains(record.id) {
            let server = try serverState(of: record.id)?.mailboxes ?? record.state.mailboxes
            guard record.remoteID == nil || server.isDisjoint(with: mailboxes) else { continue }
            // Until the action has been sent, such a message in the folder is someone else's copy, not our
            // move.
            let movedHere = try actions(of: record.id).contains { item in
                item.mayHaveRun && (rules.destination(of: item.action).map(mailboxes.contains) ?? false)
            }
            if movedHere { return record }
        }
        return candidates.filter { $0.isDetached && !condemned.contains($0.id) }.max { $0.id.rawValue < $1.id.rawValue }
    }

    private func twin(of record: Record) throws -> Record? {
        try records(where: "twin_of = ? AND detached_at IS NULL AND remote_id IS NOT NULL", [record.id])
            .first { now - $0.discoveredAt < Self.twinWindow }
    }

    /// `twin` is the same message in the new folder. The row `record` stays, as it already has the body and
    /// history.
    private mutating func merge(_ twin: Record, into record: Record) throws {
        let server = try serverState(of: twin.id) ?? twin.state
        if record.bodyState == .none, twin.bodyState != .none {
            try db.execute(sql: "UPDATE body SET message_id = ? WHERE message_id = ?", arguments: [record.id, twin.id])
            try db.execute(sql: "UPDATE attachment SET message_id = ? WHERE message_id = ?", arguments: [record.id, twin.id])
            try db.execute(sql: "DELETE FROM invitation WHERE message_id = ?", arguments: [record.id])
            try db.execute(sql: "UPDATE invitation SET message_id = ? WHERE message_id = ?", arguments: [record.id, twin.id])
            try db.execute(sql: "DELETE FROM unsubscribe_offer WHERE message_id = ?", arguments: [record.id])
            try db.execute(sql: "UPDATE unsubscribe_offer SET message_id = ? WHERE message_id = ?", arguments: [record.id, twin.id])
            try db.execute(sql: """
                UPDATE message SET (body_state, has_attachments, has_invitation, has_unsubscribe, preview) =
                    (SELECT body_state, has_attachments, has_invitation, has_unsubscribe, preview FROM message WHERE id = ?) WHERE id = ?
                """, arguments: [twin.id, record.id])
            try db.execute(sql: """
                UPDATE message_fts SET (body_text, preview) =
                    (SELECT body_text, preview FROM message_fts WHERE rowid = ?) WHERE rowid = ?
                """, arguments: [twin.id, record.id])
        }
        try db.execute(sql: "UPDATE pending_action SET message_id = ? WHERE message_id = ?", arguments: [record.id, twin.id])
        try delete(twin)
        try db.execute(sql: "UPDATE message SET remote_id = ?, unresolved_at = NULL WHERE id = ?",
                       arguments: [twin.remoteID, record.id])
        if try actions(of: record.id).isEmpty {
            try show(server, for: record)
        } else {
            try saveServerState(server, of: record.id)
            try recompute(record)
        }
    }

    // MARK: - Threads

    /// The message's thread. If the server does not provide them, a union by common Message-IDs from the
    /// headers.
    private mutating func resolveThread(for header: RemoteHeader, date: Int64) throws -> (id: ThreadID, isNew: Bool) {
        if serverThreads, let remote = header.threadID?.rawValue {
            let known = try ThreadID.fetchOne(
                db.cachedStatement(sql: "SELECT id FROM thread WHERE account_id = ? AND remote_id = ?"),
                arguments: [account, remote])
            if let known { return (known, false) }
            return (try createThread(remoteID: remote, subject: header.subject, date: date), true)
        }
        var rfcIDs: [String] = []
        for id in [header.rfcMessageID, header.inReplyTo].compactMap({ $0 }) + header.references
        where !id.isEmpty && !rfcIDs.contains(id) {
            rfcIDs.append(id)
        }
        var known: [ThreadID] = []
        var missing: [String] = []
        for rfc in rfcIDs {
            let id = try ThreadID.fetchOne(
                db.cachedStatement(sql: "SELECT thread_id FROM thread_reference WHERE account_id = ? AND rfc_id = ?"),
                arguments: [account, rfc])
            if let id {
                if !known.contains(id) { known.append(id) }
            } else {
                missing.append(rfc)
            }
        }
        let isNew = known.isEmpty
        let thread = try known.min { $0.rawValue < $1.rawValue }
            ?? createThread(remoteID: nil, subject: header.subject, date: date)
        // The message connected threads that used to look different.
        for other in known where other != thread {
            try db.execute(sql: "UPDATE message SET thread_id = ? WHERE thread_id = ?", arguments: [thread, other])
            try db.execute(sql: "UPDATE thread_reference SET thread_id = ? WHERE thread_id = ?", arguments: [thread, other])
            try db.execute(sql: "DELETE FROM thread WHERE id = ?", arguments: [other])
            touchedThreads.remove(other)
            touchedThreads.insert(thread)
        }
        for rfc in missing {
            try db.cachedStatement(sql: "INSERT INTO thread_reference (account_id, rfc_id, thread_id) VALUES (?, ?, ?)")
                .execute(arguments: [account, rfc, thread])
        }
        return (thread, isNew)
    }

    private func createThread(remoteID: String?, subject: String, date: Int64) throws -> ThreadID {
        try db.cachedStatement(sql: """
            INSERT INTO thread (account_id, remote_id, subject, last_date, message_count) VALUES (?, ?, ?, ?, 1)
            """).execute(arguments: [account, remoteID, subject, date])
        return ThreadID(rawValue: db.lastInsertedRowID)
    }

    private func updateThreads() throws {
        for thread in touchedThreads {
            let all = try Int.fetchOne(db.cachedStatement(sql: "SELECT COUNT(*) FROM message WHERE thread_id = ?"),
                                       arguments: [thread]) ?? 0
            if all == 0 {
                try db.execute(sql: "DELETE FROM thread WHERE id = ?", arguments: [thread])
                continue
            }
            // Copies of one message in different folders are one message of the thread.
            guard let row = try Row.fetchOne(db.cachedStatement(sql: """
                SELECT COUNT(DISTINCT COALESCE(rfc_message_id, id)) AS count, MAX(date) AS last,
                    (SELECT subject FROM message WHERE thread_id = ?1 AND detached_at IS NULL ORDER BY date, id LIMIT 1) AS subject
                FROM message WHERE thread_id = ?1 AND detached_at IS NULL
                """), arguments: [thread]), let last = row["last"] as Int64? else { continue }
            let count: Int = row["count"], subject: String = row["subject"] ?? ""
            try db.execute(sql: """
                UPDATE thread SET message_count = ?1, last_date = ?2, subject = ?3
                WHERE id = ?4 AND (message_count <> ?1 OR last_date <> ?2 OR subject <> ?3)
                """, arguments: [count, last, subject, thread])
        }
    }

    // MARK: - Counters

    private func updateCounts() throws {
        guard !touchedMailboxes.isEmpty else { return }
        var unreadDelta: [MailboxID: Int] = [:], totalDelta: [MailboxID: Int] = [:]
        let rows = try Row.fetchAll(db, sql: """
            SELECT s.message_id, s.state_json, m.is_read FROM server_state s JOIN message m ON m.id = s.message_id
            WHERE m.account_id = ? AND (m.detached_at IS NULL OR m.remote_id IS NOT NULL)
            """, arguments: [account])
        for row in rows {
            let server = acknowledged(try DatabaseJSON.decode(MessageState.self, from: row["state_json"]),
                                      try actions(of: row["message_id"]))
            let isRead: Bool = row["is_read"]
            for mailbox in try mailboxes(of: row["message_id"]) {
                totalDelta[mailbox, default: 0] += 1
                if !isRead { unreadDelta[mailbox, default: 0] += 1 }
            }
            for mailbox in server.mailboxes {
                totalDelta[mailbox, default: 0] -= 1
                if !server.isRead { unreadDelta[mailbox, default: 0] -= 1 }
            }
        }
        for mailbox in touchedMailboxes {
            guard let row = try Row.fetchOne(db, sql: "SELECT server_unread, server_total FROM mailbox WHERE id = ?",
                                             arguments: [mailbox]) else { continue }
            let unread: Int, total: Int
            if let server = row["server_unread"] as Int? {
                unread = max(0, server + unreadDelta[mailbox, default: 0])
            } else {
                unread = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM message_mailbox WHERE mailbox_id = ? AND is_unread = 1
                    """, arguments: [mailbox]) ?? 0
            }
            if let server = row["server_total"] as Int? {
                total = max(0, server + totalDelta[mailbox, default: 0])
            } else {
                total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_mailbox WHERE mailbox_id = ?",
                                         arguments: [mailbox]) ?? 0
            }
            try db.execute(sql: """
                UPDATE mailbox SET unread_count = ?1, total_count = ?2
                WHERE id = ?3 AND (unread_count <> ?1 OR total_count <> ?2)
                """, arguments: [unread, total, mailbox])
        }
    }
}
