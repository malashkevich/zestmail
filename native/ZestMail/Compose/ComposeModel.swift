import AppKit
import Observation
import UniformTypeIdentifiers
import ZestCore
import ZestEngine
import ZestMime
import ZestStore

/// One open message being written. Edits are saved to the database while typing.
@Observable @MainActor
final class ComposeModel {
    let id: DraftID
    /// The mailbox the message is sent from.
    let from: MailboxName
    /// The address in From, one of `senders`. nil: the mailbox's own.
    private(set) var sender: String?
    /// The signature the message has, as far as the app has put it there.
    private(set) var signature: SignatureID?
    /// There is one, but not of those in the settings: it has been changed or removed since.
    private(set) var hasOtherSignature: Bool
    var to: [EmailAddress] { didSet { changed() } }
    var cc: [EmailAddress] { didSet { changed() } }
    var bcc: [EmailAddress] { didSet { changed() } }
    var subject: String { didSet { changed() } }
    /// Bring the conversation back if nobody replies.
    var reminder: ReplyReminder? { didSet { changed() } }
    private(set) var attachments: [DraftAttachment]
    private(set) var format = EditorFormat()
    private(set) var isSending = false
    /// The message was transmitted once, and whether it arrived is unknown: ask before sending it again.
    let mayHaveBeenSent: Bool
    var problem: String?
    var showsCopies: Bool

    @ObservationIgnored let editor: EditorController
    @ObservationIgnored let suggest: @MainActor (String) -> [EmailAddress]
    @ObservationIgnored let senders: SendersModel
    @ObservationIgnored let preferences: PreferencesModel
    /// See `ComposeWindows`.
    @ObservationIgnored var archivesThread: (ThreadID) -> () -> Void = { _ in {} }
    @ObservationIgnored var onSent: () -> Void = {}
    @ObservationIgnored var onScheduled: (Date) -> Void = { _ in }
    @ObservationIgnored var onDiscarded: () -> Void = {}

    private let engine: SyncEngine
    /// The draft as it is in the database.
    @ObservationIgnored private var saved: DraftContent
    @ObservationIgnored private var html: String
    @ObservationIgnored private var quote: String?
    @ObservationIgnored private var signatureHTML: String?
    /// Another signature is on its way into the text.
    @ObservationIgnored private var signing: Task<Void, Never>?
    @ObservationIgnored private var autosave: Task<Void, Never>?
    @ObservationIgnored private var lastSave: Task<Void, any Error>?
    @ObservationIgnored private var isFinished = false

    init(draft: DraftItem, from: MailboxName, senders: SendersModel, engine: SyncEngine, preferences: PreferencesModel,
         suggest: @escaping @MainActor (String) -> [EmailAddress]) {
        id = draft.id
        mayHaveBeenSent = draft.mayHaveBeenSent
        self.from = from
        self.senders = senders
        self.engine = engine
        self.suggest = suggest
        self.preferences = preferences
        let content = draft.content.recognizingSignature(among: senders.settings.signatures)
        saved = content
        hasOtherSignature = content.signatureID == nil && MessageSignature.split(content.html) != nil
        to = content.to
        cc = content.cc
        bcc = content.bcc
        subject = content.subject
        reminder = content.reminder
        html = content.html
        quote = content.quote
        sender = content.from
        signature = content.signatureID
        signatureHTML = content.signatureHTML
        attachments = draft.attachments
        showsCopies = !content.cc.isEmpty || !content.bcc.isEmpty
        editor = EditorController(html: content.html, quote: content.quote)
        editor.onChange = { [weak self] in self?.html = $0; self?.changed() }
        editor.onFormat = { [weak self] in self?.format = $0 }
        editor.onQuoteRemoved = { [weak self] in self?.quote = nil; self?.changed() }
        editor.onProblem = { [weak self] in self?.problem = $0 }
        editor.webView.onFiles = { [weak self] in self?.attach($0) }
    }

    /// A reply starts with the text, a new message with the address.
    var startsWithBody: Bool { !to.isEmpty }
    var title: String { subject.isEmpty ? "New Message" : subject }

    private var content: DraftContent {
        var content = saved
        content.to = to; content.cc = cc; content.bcc = bcc
        content.subject = subject; content.html = html; content.quote = quote
        content.from = sender; content.signatureID = signature; content.signatureHTML = signatureHTML
        content.reminder = reminder
        return content
    }

    // MARK: - The sender

    /// nil: the address has been removed since, so the message cannot go out from it.
    var identity: SenderIdentity? { sender == nil ? senders.settings.defaultIdentity : senders.settings.identity(sender) }

    /// The signature follows the address, unless the user has chosen another one or none for this message.
    func write(from identity: SenderIdentity) {
        guard identity.email != sender else { return }
        let settings = senders.settings, usual = settings.signature(of: self.identity)?.id
        sender = identity.email
        changed()
        // An unsigned reply stays unsigned.
        if signature == usual, !hasOtherSignature, signature != nil || !isReply || preferences.value.signsReplies { sign(with: settings.signature(of: identity)) }
    }

    /// Puts the signature in the place of the one that is there. nil removes it.
    func sign(with new: MailSignature?) {
        let html = new.flatMap { MessageSignature.isEmpty($0.html) ? nil : $0.html }
        signature = new?.id
        signatureHTML = html
        hasOtherSignature = false
        changed()
        let previous = signing
        signing = Task { [editor] in
            await previous?.value
            await editor.setSignature(html)
        }
    }

    private var isReply: Bool { saved.kind != .new }

    // MARK: - Saving

    private func changed() {
        problem = nil
        autosave?.cancel()
        autosave = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            do { try await self?.save() } catch { self?.problem = "Couldn’t save the draft. \(ErrorText.describe(error))" }
        }
    }

    /// Writes go strictly in order: a later one cannot end up under an earlier one.
    private func save() async throws {
        let previous = lastSave
        let task = Task {
            _ = await previous?.result
            guard !isFinished else { return }
            let content = self.content
            guard content != saved else { return }
            try await engine.saveDraft(id, content)
            saved = content
        }
        lastSave = task
        try await task.value
    }

    private func flush() async throws {
        autosave?.cancel()
        await signing?.value
        if let html = await editor.currentHTML() { self.html = html }
        try await save()
    }

    // MARK: - Attachments

    func attach(_ urls: [URL]) {
        let files = urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        problem = files.count < urls.count ? "Folders can’t be attached. Compress them first." : nil
        guard !files.isEmpty else { return }
        updateAttachments { [engine, id] in
            try await engine.attach(files, to: id) {
                UTType(filenameExtension: $0.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            }
        }
    }

    func removeAttachment(_ attachment: DraftAttachment) {
        updateAttachments { [engine, id] in try await engine.removeAttachment(attachment.id, from: id) }
    }

    private func updateAttachments(_ change: @escaping @Sendable () async throws -> Void) {
        let previous = lastSave
        // In the same queue as the saves: sending will wait until the files are copied.
        lastSave = Task {
            _ = await previous?.result
            guard !isFinished else { return }
            do { try await change() } catch { problem = ErrorText.describe(error) }
            if let draft = try? await engine.store.draft(id).fetch() { attachments = draft.attachments }
        }
    }

    // MARK: - Finishing

    /// The message answers a conversation that can be archived together with sending.
    var canArchive: Bool { saved.kind == .reply && saved.threadID != nil }
    /// What the main button does.
    var archivesByDefault: Bool { canArchive && preferences.value.sendsAndArchives }

    /// The text speaks of an attachment and there is none.
    func lacksAttachment() async -> Bool {
        await signing?.value
        if let html = await editor.currentHTML() { self.html = html }
        // One may be being copied.
        _ = await lastSave?.result
        guard attachments.isEmpty, AttachmentMention.isPresent(in: html) else { return false }
        // A pasted picture may be what is meant.
        return !MessageSignature.removed(from: html).contains("<img src=\"data:")
    }

    /// - Parameter date: when to send; nil: now.
    func send(archiving: Bool = false, at date: Date? = nil) async {
        guard !isSending, !isFinished else { return }
        isSending = true
        problem = nil
        defer { isSending = false }
        do {
            try await flush()
            // An attachment may have been dropped while the text was being saved.
            _ = await lastSave?.result
            if problem != nil { return }
            let delay = preferences.undoSendDelay
            let isArchiving = archiving && canArchive
            let leave = isArchiving ? saved.threadID.map(archivesThread) : nil
            if let date {
                try await engine.schedule(id, at: date, archiving: isArchiving)
            } else if mayHaveBeenSent {
                try await engine.sendAgain(id, undoDelay: delay, archiving: isArchiving)
            } else {
                try await engine.send(id, undoDelay: delay, archiving: isArchiving)
            }
            leave?()
            isFinished = true
            if let date { onScheduled(date) } else { onSent() }
        } catch {
            problem = ErrorText.describe(error)
        }
    }

    /// The window is closing: the edits stay in drafts. false means saving failed and the window must not be
    /// closed.
    func close() async -> Bool {
        guard !isFinished else { return true }
        do {
            try await flush()
            isFinished = true
            try await engine.closeDraft(id)
            return true
        } catch {
            isFinished = false
            problem = "Couldn’t save the draft. \(ErrorText.describe(error))"
            return false
        }
    }

    func discard() async {
        autosave?.cancel()
        _ = await lastSave?.result
        do {
            try await engine.discardDraft(id)
            isFinished = true
            onDiscarded()
        } catch {
            problem = ErrorText.describe(error)
        }
    }

    /// There is something to lose on "Discard".
    var hasContent: Bool { !content.isBlank || !attachments.isEmpty }
}
