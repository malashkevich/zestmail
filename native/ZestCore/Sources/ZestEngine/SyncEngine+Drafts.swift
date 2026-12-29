import Foundation
import ZestCore
import ZestMime
import ZestStore

// Drafts and sending.
//
// The compose window works with a draft in the database: open → `saveDraft` while typing → `send`, `closeDraft`
// or `discardDraft`. The draft is written to the server after the window closes, not on every edit.
//
// Sending: the built message is saved to disk together with the queue row, so it survives quitting the app. The
// server cannot recognize repeats, so a message is never blindly sent twice: if the outcome is unknown (dropped
// connection, crash), we first search Sent by Message-ID and only then try again. If the backend's search cannot
// prove that the message was not sent, we do not try again at all: the user decides (`sendAgain`, `markAsSent`,
// `discardDraft`).
//
// If the server does not put a copy in Sent itself, the built message stays on disk after sending until the backend
// says that Sent has it, also across launches.
extension SyncEngine {
    /// The attachment limit of one message: they are a third larger in base64, and Gmail accepts 35 MB.
    public static let maxAttachmentsSize = 25 * 1_048_576

    // MARK: - Opening a draft

    /// A new message. Without `content.from` it goes out from the default address.
    /// - Parameter signed: start it with the signature of that address.
    public func createDraft(_ content: DraftContent = .init(), signed: Bool = false, underText: Bool = false) async throws -> DraftID {
        let senders = try await store.senders(of: account).fetch()
        return try await store.createDraft(prepared(content, senders: senders, signed: signed, underText: underText), account: account)
    }

    /// A reply or a forward. Loads the body of the original message if it is not there yet. It goes out from the address
    /// the original message was sent to.
    /// - Parameter signed: put the signature of that address above the quote.
    public func createDraft(_ kind: ReplyKind, to message: MessageID, signed: Bool = false) async throws -> DraftID {
        let (detail, parsed) = try await source(message)
        let own = try await store.ownAddresses(of: account), senders = try await store.senders(of: account).fetch()
        var content = DraftBuilder.content(kind, to: parsed, threadID: detail.row.threadID, own: own)
        content.from = senders.identity(among: DraftBuilder.addressed(parsed, own: own))?.email
        let id = try await store.createDraft(prepared(content, senders: senders, signed: signed), account: account)
        if kind == .forward { try await copyAttachments(of: parsed, to: id) }
        return id
    }

    private func prepared(_ content: DraftContent, senders: SenderSettings, signed: Bool, underText: Bool = false) -> DraftContent {
        var content = content
        let identity = senders.identity(content.from) ?? senders.defaultIdentity
        content.from = identity?.email
        return signed ? content.signed(senders.signature(of: identity), underText: underText) : content
    }

    /// Opens a message from the drafts folder. If it is already being edited here, continues that edit.
    public func editDraft(_ message: MessageID) async throws -> DraftID {
        // The message must be ours: a draft of another account would go out from this one.
        _ = try await store.bodyTarget(message, account: account)
        if let id = try await store.localDraft(for: message) {
            try await openDraft(id)
            return id
        }
        let (detail, parsed) = try await source(message)
        guard let remoteID = try await store.bodyTarget(message, account: account).remoteID else { throw EngineError.messageUnavailable }
        if replacedDrafts.contains(remoteID) {
            // The new version is already on the server but the database still has the previous one: an edit
            // would erase the fresher text.
            try await syncAfterDrafts()
            throw EngineError.messageUnavailable
        }
        // While the message was loading, a second click may have opened it.
        if let id = try await store.localDraft(for: message) { return id }
        var content = DraftBuilder.content(draft: parsed, threadID: detail.row.threadID)
        content.from = try await store.senders(of: account).fetch().identity(parsed.from.first?.email)?.email
        let id = try await store.createDraft(content, remoteID: remoteID, account: account)
        try await copyAttachments(of: parsed, to: id)
        return id
    }

    /// Opens a draft that is not on the server yet. A message waiting to be sent, or one that failed to send,
    /// goes back to drafts. One that may have been sent stays marked so: opening it is not a decision yet.
    public func openDraft(_ id: DraftID) async throws {
        try await refuseForeign(id)
        guard let draft = try await store.draft(id).fetch() else { throw StoreError.draftNotFound }
        switch draft.state {
        case .editing:
            // One that waits for its time is an ordinary draft again. First it is opened: a closed draft that nothing
            // needs any more can be dropped at any moment, the server has the same one.
            try await store.setDraftOpen(id, true)
            if try await store.unscheduleDraft(id) { try await restoreArchived(with: id) }
        case .failed where draft.mayHaveBeenSent: break
        case .queued, .failed:
            guard try await store.cancelOutgoing(id) else { throw EngineError.messageIsBeingSent }
            try await restoreArchived(with: id)
        case .sending, .checking: throw EngineError.messageIsBeingSent
        }
        try await store.setDraftOpen(id, true)
    }

    /// A window can outlive a switch of accounts. A draft of another account must not be composed with this one's
    /// address. A draft that no longer exists is not an error here.
    private func refuseForeign(_ id: DraftID) async throws {
        if let owner = try await store.owner(of: id), owner != account { throw StoreError.draftNotFound }
    }

    private func source(_ message: MessageID) async throws -> (MessageDetail, ParsedMessage) {
        try await loadBody(message)
        guard let detail = try await store.message(message).fetch(), let body = detail.body else {
            throw EngineError.messageUnavailable
        }
        // From the source, not from the database: it has Reply-To, Bcc and the attachment contents.
        guard let parsed = await Self.parseFile(body.rawURL) else { throw EngineError.unreadableMessage }
        return (detail, parsed)
    }

    @concurrent
    private static func parseFile(_ url: URL) async -> ParsedMessage? {
        (try? Data(contentsOf: url)).flatMap { try? MimeParser.parse($0) }
    }

    private func copyAttachments(of message: ParsedMessage, to id: DraftID) async throws {
        do {
            for part in message.attachments where !DraftBuilder.isEmbedded(part, in: message) {
                try await store.addDraftAttachment(DraftFile(filename: part.filename, mimeType: part.mimeType,
                                                             content: .data(part.data), isEdit: false), to: id)
            }
        } catch {
            // A message missing some attachments is worse than an error.
            try? await store.closeDraft(id)
            throw error
        }
    }

    private func ownerEmail() async throws -> String {
        let account = self.account
        return try await store.accounts().fetch().first { $0.id == account }?.email ?? ""
    }

    // MARK: - Editing

    public func saveDraft(_ id: DraftID, _ content: DraftContent) async throws {
        try await refuseForeign(id)
        try await store.updateDraft(id, content)
    }

    public func attach(_ files: [URL], to id: DraftID, mimeType: @Sendable (URL) -> String) async throws {
        try await refuseForeign(id)
        guard let draft = try await store.draft(id).fetch() else { throw StoreError.draftNotFound }
        var total = draft.attachments.reduce(0) { $0 + $1.size }
        for file in files { total += try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        guard total <= Self.maxAttachmentsSize else { throw EngineError.attachmentsTooLarge(limit: Self.maxAttachmentsSize) }
        for file in files {
            try await store.addDraftAttachment(DraftFile(filename: file.lastPathComponent, mimeType: mimeType(file),
                                                         content: .file(file), isEdit: true), to: id)
        }
    }

    public func removeAttachment(_ attachment: DraftAttachment.ID, from id: DraftID) async throws {
        try await refuseForeign(id)
        try await store.removeDraftAttachment(attachment, from: id)
    }

    /// The window is closed: the edits go to the drafts on the server. An empty new message disappears.
    public func closeDraft(_ id: DraftID) async throws {
        try await refuseForeign(id)
        if let draft = try await store.draft(id).fetch(), draft.content.isBlank, draft.attachments.isEmpty {
            try await store.finishDraft(id)
        } else {
            try await store.closeDraft(id)
        }
        kickDrafts()
    }

    /// Discard the draft, including its version on the server.
    public func discardDraft(_ id: DraftID) async throws {
        try await refuseForeign(id)
        guard try await store.finishDraft(id) else { throw EngineError.messageIsBeingSent }
        kickDrafts()
    }

    // MARK: - Sending

    /// Puts the message in the queue. Returns the time until which it can be taken back with `undoSend`.
    /// - Parameters:
    ///   - undoDelay: how long that is; nil means as in the configuration.
    ///   - archiving: also archive the conversation the message answers. Only what is in the Inbox: a message filed elsewhere
    ///     stays there. Taking the message back brings the conversation back too. Throws `EngineError.noMailbox`, before
    ///     anything is sent, if the account has no archive.
    @discardableResult
    public func send(_ id: DraftID, undoDelay: Duration? = nil, archiving: Bool = false) async throws -> Date {
        guard archiving else { return try await enqueue(id, undoDelay: undoDelay) }
        return try await archivingConversation(of: id) { try await self.enqueue(id, undoDelay: undoDelay) }
    }

    func archivingConversation(of id: DraftID, _ send: () async throws -> Date) async throws -> Date {
        try await refuseForeign(id)
        guard let draft = try await store.draft(id).fetch() else { throw StoreError.draftNotFound }
        let messages = try await store.inboxMessages(answeredBy: draft.content, account: account)
        guard !messages.isEmpty else { return try await send() }
        let archive: MailboxRole = capabilities.containerKind == .folders ? .archive : .inbox
        guard try await store.mailbox(of: account, role: archive).fetch() != nil else { throw EngineError.noMailbox(archive) }
        // Written down first: the message can be taken back as soon as it is in the queue.
        try await store.setArchived(messages, with: id)
        let date: Date
        do { date = try await send() } catch {
            try? await store.setArchived(nil, with: id)
            throw error
        }
        // The message is on its way already: a failure here is no reason to say it was not sent.
        _ = try? await perform(.archive(messages))
        return date
    }

    /// The message was taken back: so is the archiving that went with it.
    private func restoreArchived(with id: DraftID) async throws {
        guard let messages = try await store.draft(id).fetch()?.content.archived, !messages.isEmpty else { return }
        try await store.setArchived(nil, with: id)
        if let inbox = try await store.mailbox(of: account, role: .inbox).fetch() { try await perform(.move(messages, to: inbox.id)) }
    }

    func checkBeforeSending(_ draft: DraftItem) throws {
        guard !draft.content.recipients.isEmpty else { throw EngineError.noRecipients }
        if let wrong = draft.content.recipients.first(where: { !$0.isValid }) { throw EngineError.invalidAddress(wrong.email) }
        guard draft.attachments.reduce(0, { $0 + $1.size }) <= Self.maxAttachmentsSize else {
            throw EngineError.attachmentsTooLarge(limit: Self.maxAttachmentsSize)
        }
    }

    /// Its time has come. Does nothing if the user has taken it back by now.
    func sendScheduled(_ id: DraftID) async throws { _ = try await enqueue(id, undoDelay: .zero, isScheduled: true) }

    private func enqueue(_ id: DraftID, undoDelay: Duration?, isScheduled: Bool = false) async throws -> Date {
        try await refuseForeign(id)
        guard let draft = try await store.draft(id).fetch() else { throw StoreError.draftNotFound }
        try checkBeforeSending(draft)
        let (rfc822, messageID) = try await compose(draft)
        let file = try await store.outgoingFile(for: id)
        try rfc822.write(to: file.url, options: .atomic)
        let sendAfter = Date().addingTimeInterval((undoDelay ?? configuration.undoSendDelay) / .seconds(1))
        let remindAt = draft.content.reminder?.due(sentAt: configuration.now().addingTimeInterval(sendAfter.timeIntervalSinceNow))
        try await store.addReminder(rfcMessageID: messageID, draft: id, due: remindAt, now: configuration.now(), account: account)
        try await store.enqueueDraft(id, rfc822Path: file.path, rfcMessageID: messageID, sendAfter: sendAfter, isScheduled: isScheduled)
        if remindAt != nil { await armScheduleTimer(checked: configuration.now()) }
        // The user is waiting: don't sit out the pause left from earlier failures.
        draftsPausedUntil = nil
        await scheduleDrafts()
        return sendAfter
    }

    /// Sends a message that failed once more. One that `mayHaveBeenSent` goes out exactly as it was, unless it was
    /// edited; the recipient may get it twice, so ask the user first. Returns the same as `send`.
    @discardableResult
    public func sendAgain(_ id: DraftID, undoDelay: Duration? = nil, archiving: Bool = false) async throws -> Date {
        guard archiving else { return try await enqueueAgain(id, undoDelay: undoDelay) }
        return try await archivingConversation(of: id) { try await self.enqueueAgain(id, undoDelay: undoDelay) }
    }

    private func enqueueAgain(_ id: DraftID, undoDelay: Duration?) async throws -> Date {
        try await refuseForeign(id)
        guard let draft = try await store.draft(id).fetch() else { throw StoreError.draftNotFound }
        guard case .failed = draft.state else { throw EngineError.messageIsBeingSent }
        let sendAfter = Date().addingTimeInterval((undoDelay ?? configuration.undoSendDelay) / .seconds(1))
        guard try await store.resendUnconfirmed(id, sendAfter: sendAfter) else { return try await enqueue(id, undoDelay: undoDelay) }
        draftsPausedUntil = nil
        await scheduleDrafts()
        return sendAfter
    }

    /// The user knows that a message that `mayHaveBeenSent` did go out: the draft is no longer needed. false if
    /// the message is not in this state (any more).
    ///
    /// If the server keeps no copies itself, the message is first put in Sent, exactly as it was transmitted: later
    /// edits are not in it. If that fails (no network, the server refuses), throws the reason and changes nothing:
    /// the draft may be the only copy of the text. It can be called again; there will not be a second copy.
    @discardableResult
    public func markAsSent(_ id: DraftID) async throws -> Bool {
        try await refuseForeign(id)
        guard let item = try await store.unconfirmedOutgoing(id) else { return false }
        if !capabilities.keepsSentCopy {
            let rfc822 = try Data(contentsOf: item.rfc822URL)
            try await call { [backend] in try await backend.saveSentCopy(rfc822) }
        }
        // The user may have decided otherwise while the copy was being saved.
        guard try await store.confirmOutgoing(id) else { return false }
        if !capabilities.keepsSentCopy { background { try await $0.syncAfterDrafts() } }
        kickDrafts()
        return true
    }

    /// Take the message back before it is sent; the draft is open again. false means it is too late.
    public func undoSend(_ id: DraftID) async throws -> Bool {
        try await refuseForeign(id)
        guard try await store.cancelOutgoing(id) else { return false }
        try await restoreArchived(with: id)
        try await store.setDraftOpen(id, true)
        return true
    }

    /// Send everything that is waiting without the undo delay, and write the drafts. Before quitting the app.
    public func flushDrafts() async throws {
        try await store.sendOutgoingNow(account: account)
        draftsPausedUntil = nil
        try await coalesced(.drafts) { try await self.drainDrafts() }
    }

    /// - Parameter isDraft: only to be saved. Then an address that has been removed is no obstacle, the user will hear about
    ///   it when sending.
    private func compose(_ draft: DraftItem, isDraft: Bool = false) async throws -> (Data, messageID: String) {
        let senders = try await store.senders(of: account).fetch(), chosen = draft.content.from
        let identity = senders.identity(chosen)
        if let chosen, identity == nil, !isDraft { throw EngineError.identityUnavailable(chosen) }
        let owner = try await ownerEmail(), email = identity?.email ?? chosen ?? owner
        let name = try await ownName(identity: identity, email: email, owner: owner, senders: senders)
        let messageID = MessageComposer.newMessageID(for: email)
        return (try await Self.compose(draft, from: ParsedAddress(name: name, email: email), replyTo: identity?.replyTo, messageID: messageID), messageID)
    }

    /// The name set for the address. Without one: as in the latest sent messages from it, then as for the account's own
    /// address.
    private func ownName(identity: SenderIdentity?, email: String, owner: String, senders: SenderSettings) async throws -> String? {
        if let name = identity?.name { return name }
        if let name = try await learnedName(email) { return name }
        guard email.caseInsensitiveCompare(owner) != .orderedSame else { return nil }
        if let name = senders.identity(owner)?.name { return name }
        return try await learnedName(owner)
    }

    /// The name the address had most often in the latest sent messages; of equally frequent ones, the latest. One message
    /// must not decide: another mail app may have sent a few under a name of its own. Its test messages, which go from the
    /// address to itself, do not count at all.
    private func learnedName(_ email: String) async throws -> String? {
        guard let sent = try await store.mailbox(of: account, role: .sent).fetch() else { return nil }
        func isSame(_ address: EmailAddress) -> Bool { address.email.caseInsensitiveCompare(email) == .orderedSame }
        var counts: [String: Int] = [:], names: [String] = []
        for row in try await store.messages(in: sent.id, limit: 50).fetch() where row.to.isEmpty || !row.to.allSatisfy(isSame) {
            guard let name = row.from.first(where: isSame)?.name, !name.isEmpty, !name.contains("@") else { continue }
            if counts[name] == nil { names.append(name) }
            counts[name, default: 0] += 1
        }
        // `names` is newest first, and `max` keeps the first of equal ones.
        return names.max { counts[$0, default: 0] < counts[$1, default: 0] }
    }

    @concurrent
    private static func compose(_ draft: DraftItem, from: ParsedAddress, replyTo: String?, messageID: String) async throws -> Data {
        MessageComposer.compose(try DraftBuilder.outgoing(draft, from: from, replyTo: replyTo, messageID: messageID))
    }

    // MARK: - Queue

    func kickDrafts() {
        guard isRunning, status.connection != .authenticationRequired else { return }
        if let until = draftsPausedUntil, until > .now { return }
        background { engine in try await engine.coalesced(.drafts) { try await engine.drainDrafts() } }
    }

    /// Wake up for the next deadline: the end of the undo time, a check, the end of a pause.
    private func scheduleDrafts() async {
        draftsTimer?.cancel(); draftsTimer = nil
        guard isRunning else { return }
        var wait: Duration?
        if let date = try? await store.nextDraftWorkDate(account: account, verifyDelay: configuration.sendVerifyDelay) {
            wait = .seconds(max(date.timeIntervalSinceNow, 0))
        }
        if let until = draftsPausedUntil, until > .now { wait = max(wait ?? .zero, until - .now) }
        guard let wait, isRunning else { return }
        draftsTimer?.cancel()
        draftsTimer = Task { [weak self] in
            // A margin: times in the database are compared to the millisecond.
            guard (try? await Task.sleep(for: wait + .milliseconds(5))) != nil else { return }
            await self?.kickDrafts()
        }
    }

    /// Does everything that can be done now. Throws when the common retry should continue (no network, sign-in
    /// needed).
    private func drainDrafts() async throws {
        var changedServer = false
        defer { if changedServer { background { try await $0.syncAfterDrafts() } } }
        do {
            while true {
                try Task.checkCancellation()
                guard let work = try await store.takeDraftWork(account: account, verifyDelay: configuration.sendVerifyDelay)
                else { break }
                if try await perform(work) { changedServer = true }
                draftsFailures = 0
            }
        } catch {
            switch Failure(error) {
            case .offline, .rateLimited, .authentication, .cancelled: throw error
            case .transient, .permanent:
                draftsPausedUntil = .now + backoff(draftsFailures)
                draftsFailures += 1
            }
        }
        await scheduleDrafts()
    }

    /// The new message in Sent and the changes in drafts go straight to the database.
    private func syncAfterDrafts() async throws {
        switch capabilities.syncScope {
        case .account: try await syncScope(.account)
        case .mailbox: for scope in try await store.trackedScopes(of: account) { try await syncScope(scope) }
        }
    }

    /// true means something changed on the server.
    private func perform(_ work: DraftWork) async throws -> Bool {
        switch work {
        case let .send(item): return try await deliver(item)
        case let .verify(item):
            if try await isInSent(item) {
                try await store.completeOutgoing(item.draftID)
                return true
            }
            guard capabilities.confirmsUnsent else {
                try await store.markOutgoingUnconfirmed(item.draftID, message: Self.unconfirmedMessage)
                return false
            }
            if item.attempt >= configuration.maxSendAttempts {
                try await store.failOutgoing(item.draftID, message: "The mail server kept failing to send this message.")
            } else {
                try await store.retryOutgoing(item.draftID)
            }
            return false
        case let .saveSentCopy(item): return try await saveSentCopy(item)
        case let .deleteRemote(id, remoteID):
            do {
                try await call { [backend] in try await backend.deleteDraft(remoteID) }
            } catch {
                // The refusal is final: retrying is pointless, the draft will stay on the server.
                guard case .permanent = Failure(error) else { throw error }
            }
            try await store.remoteDraftDeleted(id)
            return true
        case let .push(draft, replacing, thread, revision):
            return try await push(draft, replacing: replacing, thread: thread, revision: revision)
        }
    }

    /// Shown as is, also after the words "Not sent."
    private static let unconfirmedMessage = """
        The connection was lost before the mail server confirmed this message, so it may have been delivered. \
        Sending it again could create a duplicate.
        """

    private func isInSent(_ item: OutboxItem) async throws -> Bool {
        do {
            return try await call { [backend] in try await backend.findSent(rfcMessageID: item.rfcMessageID) } != nil
        } catch {
            switch Failure(error) {
            // The server refuses to search. If the user decides anyway, don't keep them waiting forever.
            case .transient where !capabilities.confirmsUnsent, .permanent where !capabilities.confirmsUnsent: return false
            default: throw error
            }
        }
    }

    /// Writes down how sending ended. A cancelled task (the engine is stopping) must not lose that: the message
    /// would stay "sending", which after a launch means an unknown outcome.
    private func record(_ write: @escaping @Sendable (Store) async throws -> Void) async throws {
        try await Task { [store] in try await write(store) }.value
    }

    private func deliver(_ item: OutboxItem) async throws -> Bool {
        guard let rfc822 = try? Data(contentsOf: item.rfc822URL) else {
            try await record {
                try await $0.failOutgoing(item.draftID, message: "The message file is missing. Open the message and send it again.")
            }
            return false
        }
        do {
            let sent = try await call { [backend] in try await backend.send(rfc822, replyingTo: item.thread) }
            let account = self.account
            try? await record { try await $0.messageSent(item.rfcMessageID, as: sent, account: account) }
        } catch let error as NotSentError {
            if item.attempt >= configuration.maxSendAttempts {
                try await record { try await $0.failOutgoing(item.draftID, message: error.message) }
            } else {
                let next = Date().addingTimeInterval(configuration.sendVerifyDelay / .seconds(1))
                try await record { try await $0.retryOutgoing(item.draftID, at: next) }
            }
            return false
        } catch {
            switch Failure(error) {
            case .offline, .rateLimited, .authentication:
                try await record { try await $0.requeueOutgoing(item.draftID) }
                throw error
            case .cancelled:
                try await record { try await $0.markOutgoingUnknown(item.draftID) }
                throw error
            case .transient:
                try await record { try await $0.markOutgoingUnknown(item.draftID) }
                return false
            case .permanent(let failure):
                if failure.code == .notFound, item.thread != nil {
                    // The thread was deleted while the reply was being written: the message will go as a
                    // separate one.
                    try await record { try await $0.requeueOutgoing(item.draftID, withoutThread: true) }
                } else {
                    try await record { try await $0.failOutgoing(item.draftID, message: failure.message) }
                }
                return false
            }
        }
        let isDone = capabilities.keepsSentCopy
        try await record { isDone ? try await $0.completeOutgoing(item.draftID) : try await $0.acceptOutgoing(item.draftID) }
        return true
    }

    /// Never gives up: the file may be the only copy of the message. A refusal only postpones this one copy.
    private func saveSentCopy(_ item: OutboxItem) async throws -> Bool {
        // Without the file there is nothing to save.
        if FileManager.default.fileExists(atPath: item.rfc822URL.path(percentEncoded: false)) {
            do {
                let rfc822 = try Data(contentsOf: item.rfc822URL)
                try await call { [backend] in try await backend.saveSentCopy(rfc822) }
            } catch {
                switch Failure(error) {
                case .offline, .rateLimited, .authentication, .cancelled: throw error
                case .transient, .permanent:
                    // Every attempt uploads the whole message, so the pauses grow longer than usual.
                    let wait = min(configuration.retryBaseDelay * (1 << min(item.attempt, 16)), configuration.retryMaxDelay * 12)
                    try await store.postponeSentCopy(item.draftID, until: Date().addingTimeInterval(wait / .seconds(1)))
                    return false
                }
            }
        }
        try await record { try await $0.sentCopySaved(item.draftID) }
        return true
    }

    private func push(_ draft: DraftItem, replacing: RemoteMessageID?, thread: RemoteThreadID?, revision: Int64) async throws -> Bool {
        let (rfc822, _) = try await compose(draft, isDraft: true)
        do {
            let id: RemoteMessageID
            do {
                id = try await call { [backend] in try await backend.saveDraft(rfc822, replacing: replacing, replyingTo: thread) }
            } catch BackendError.notFound where thread != nil {
                id = try await call { [backend] in try await backend.saveDraft(rfc822, replacing: replacing, replyingTo: nil) }
            }
            if let replacing, replacing != id { replacedDrafts.insert(replacing) }
            try await store.draftPushed(draft.id, remoteID: id, revision: revision)
            return true
        } catch {
            guard case let .permanent(failure) = Failure(error) else { throw error }
            try await store.draftPushFailed(draft.id, message: failure.message, revision: revision)
            return false
        }
    }
}
