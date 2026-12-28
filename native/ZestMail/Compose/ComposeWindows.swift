import AppKit
import SwiftUI
import ZestCore
import ZestEngine
import ZestStore

/// The compose windows of one mailbox: one per draft. They stay open while another mailbox is on the screen.
@MainActor
final class ComposeWindows {
    private let store: Store
    private let engine: SyncEngine
    private let directory: PeopleDirectory
    private let senders: SendersModel
    private let from: MailboxName
    private let preferences: PreferencesModel
    private var controllers: [DraftID: ComposeWindowController] = [:]
    var onSent: (DraftID) -> Void = { _ in }
    /// The message waits until this moment.
    var onScheduled: (Date) -> Void = { _ in }
    /// A reply is about to be sent and its thread archived. The result is called when that is done.
    var archivesThread: (ThreadID) -> () -> Void = { _ in {} }

    init(store: Store, engine: SyncEngine, directory: PeopleDirectory, senders: SendersModel, from: MailboxName, preferences: PreferencesModel) {
        self.store = store; self.engine = engine; self.directory = directory; self.senders = senders
        self.from = from; self.preferences = preferences
    }

    var isEmpty: Bool { controllers.isEmpty }
    var openIDs: [DraftID] { Array(controllers.keys) }
    #if DEBUG
    var debugControllers: [ComposeWindowController] { Array(controllers.values) }
    #endif

    @discardableResult
    func open(_ id: DraftID) async throws -> ComposeModel {
        if let controller = controllers[id] {
            controller.show()
            return controller.model
        }
        guard let draft = try await store.draft(id).fetch() else { throw StoreError.draftNotFound }
        // While the database was being read, a second click may have opened the window.
        if let controller = controllers[id] { return controller.model }
        let model = ComposeModel(draft: draft, from: from, senders: senders, engine: engine, preferences: preferences) { [directory] in directory.suggest($0) }
        let controller = ComposeWindowController(model: model, after: controllers.values.first { $0.window.isKeyWindow }?.window)
        controller.onClosed = { [weak self] in self?.controllers[id] = nil }
        model.onSent = { [weak self, weak controller] in
            controller?.closeNow()
            self?.onSent(id)
        }
        model.onScheduled = { [weak self, weak controller] in
            controller?.closeNow()
            self?.onScheduled($0)
        }
        model.archivesThread = { [weak self] in self?.archivesThread($0) ?? {} }
        model.onDiscarded = { [weak controller] in controller?.closeNow() }
        controllers[id] = controller
        controller.show()
        return model
    }

    /// Save everything and close the windows.
    func closeAll() async {
        for controller in Array(controllers.values) {
            controller.commitFields()
            _ = await controller.model.close()
            controller.closeNow()
        }
    }
}

/// A compose window. The window itself catches ⌘⏎ and ⇧⌘⏎: otherwise the editor would take them for a line break.
final class ComposeWindow: NSWindow {
    var onSend: () -> Void = {}
    /// The other way to send, see `ComposeModel.canArchive`.
    var onSendOtherwise: () -> Void = {}
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if [36, 76].contains(event.keyCode), modifiers == .command || modifiers == [.command, .shift] {
            if !event.isARepeat { modifiers == .command ? onSend() : onSendOtherwise() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class ComposeWindowController: NSObject, NSWindowDelegate {
    let model: ComposeModel
    let window: ComposeWindow
    var onClosed: () -> Void = {}
    private var isClosing = false
    /// The questions before sending are being asked.
    private var isAsking = false

    init(model: ComposeModel, after previous: NSWindow?) {
        self.model = model
        window = ComposeWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 540, height: 340)
        window.title = model.title
        window.delegate = self
        window.contentView = NSHostingView(rootView: ComposeView(model: model, actions: ComposeActions(
            send: { [weak self] in self?.send() },
            sendOtherwise: { [weak self] in self?.sendOtherwise() },
            sendLater: { [weak self] in self?.send(at: $0) },
            attach: { [weak self] in self?.chooseFiles() },
            discard: { [weak self] in self?.discard() },
            titleChanged: { [weak window] in window?.title = $0 })))
        window.onSend = { [weak self] in self?.send() }
        window.onSendOtherwise = { [weak self] in self?.sendOtherwise() }
        if let previous {
            window.setFrame(previous.frame, display: false)
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: previous.frame.minX + 24, y: previous.frame.maxY - 24)))
        } else {
            window.center()
        }
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        if model.startsWithBody {
            model.editor.focus()
        } else {
            window.contentView?.layoutSubtreeIfNeeded()
            focusRecipients()
            // SwiftUI may not have made the field yet, or have taken the cursor away while it was finishing the window.
            DispatchQueue.main.async { [weak self] in self?.focusRecipients() }
        }
    }

    /// Unless the cursor is in some text already.
    private func focusRecipients() {
        guard !(window.firstResponder is NSText), let field = firstRecipients(in: window.contentView) else { return }
        window.makeFirstResponder(field)
    }

    /// The field "To": it is above the other ones.
    private func firstRecipients(in view: NSView?) -> RecipientInput? {
        guard let view else { return nil }
        return view as? RecipientInput ?? view.subviews.lazy.compactMap { self.firstRecipients(in: $0) }.first
    }

    /// Close without questions and saving: everything is already done.
    func closeNow() {
        guard !isClosing else { return }
        isClosing = true
        window.close()
        onClosed()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        commitFields()
        Task { if await model.close() { closeNow() } }
        return false
    }

    /// An unfinished address becomes a chip when the field loses the cursor.
    func commitFields() {
        if window.firstResponder is NSText { window.makeFirstResponder(nil) }
    }

    /// The way the settings say.
    func send() { send(archiving: model.archivesByDefault) }

    /// The other way. A message that answers nothing has only one.
    func sendOtherwise() {
        guard model.canArchive else { return NSSound.beep() }
        send(archiving: !model.archivesByDefault)
    }

    /// Archives or not as the main button does.
    func send(at date: Date) { send(archiving: model.archivesByDefault, at: date) }

    private func send(archiving: Bool, at date: Date? = nil) {
        guard !isAsking, !model.isSending else { return }
        commitFields()
        isAsking = true
        Task {
            defer { isAsking = false }
            if await isReadyToSend() { await model.send(archiving: archiving, at: date) }
        }
    }

    /// Asks about whatever may be a mistake, one thing after another.
    private func isReadyToSend() async -> Bool {
        if model.mayHaveBeenSent,
           await !confirm(SendAgainQuestion.title, text: SendAgainQuestion.text, button: SendAgainQuestion.button) { return false }
        if model.subject.allSatisfy(\.isWhitespace), await !confirm("Send this message without a subject?", button: "Send") { return false }
        if await model.lacksAttachment(),
           await !confirm("Send without an attachment?", text: "The message mentions an attachment, but nothing is attached.", button: "Send") { return false }
        return true
    }

    private func discard() {
        guard model.hasContent else {
            Task { await model.discard() }
            return
        }
        Task {
            if await confirm("Discard this draft?", text: "You can’t undo this.", button: "Discard", isDestructive: true) { await model.discard() }
        }
    }

    private func confirm(_ title: String, text: String = "", button: String, isDestructive: Bool = false) async -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button).hasDestructiveAction = isDestructive
        alert.addButton(withTitle: "Cancel")
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.beginSheetModal(for: window) { [model] in if $0 == .OK { model.attach(panel.urls) } }
    }
}
