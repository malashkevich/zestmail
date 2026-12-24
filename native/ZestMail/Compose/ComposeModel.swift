import AppKit
import Observation
import UniformTypeIdentifiers
import ZestCore
import ZestEngine
import ZestStore

/// One open message being written. Edits are saved to the database while typing.
@Observable @MainActor
final class ComposeModel {
    let id: DraftID
    /// The mailbox the message is sent from.
    let from: MailboxName
    var to: [EmailAddress] { didSet { changed() } }
    var cc: [EmailAddress] { didSet { changed() } }
    var bcc: [EmailAddress] { didSet { changed() } }
    var subject: String { didSet { changed() } }
    private(set) var attachments: [DraftAttachment]
    private(set) var format = EditorFormat()
    private(set) var isSending = false
    /// The message was transmitted once, and whether it arrived is unknown: ask before sending it again.
    let mayHaveBeenSent: Bool
    var problem: String?
    var showsCopies: Bool

    @ObservationIgnored let editor: EditorController
    @ObservationIgnored let suggest: @MainActor (String) -> [EmailAddress]
    @ObservationIgnored private let preferences: PreferencesModel
    @ObservationIgnored var onSent: () -> Void = {}
    @ObservationIgnored var onDiscarded: () -> Void = {}

    private let engine: SyncEngine
    /// The draft as it is in the database.
    @ObservationIgnored private var saved: DraftContent
    @ObservationIgnored private var html: String
    @ObservationIgnored private var quote: String?
    @ObservationIgnored private var autosave: Task<Void, Never>?
    @ObservationIgnored private var lastSave: Task<Void, any Error>?
    @ObservationIgnored private var isFinished = false

    init(draft: DraftItem, from: MailboxName, engine: SyncEngine, preferences: PreferencesModel,
         suggest: @escaping @MainActor (String) -> [EmailAddress]) {
        id = draft.id
        mayHaveBeenSent = draft.mayHaveBeenSent
        self.from = from
        self.engine = engine
        self.suggest = suggest
        self.preferences = preferences
        let content = draft.content
        saved = content
        to = content.to
        cc = content.cc
        bcc = content.bcc
        subject = content.subject
        html = content.html
        quote = content.quote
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
        return content
    }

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

    func send() async {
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
            if mayHaveBeenSent { try await engine.sendAgain(id, undoDelay: delay) } else { try await engine.send(id, undoDelay: delay) }
            isFinished = true
            onSent()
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
