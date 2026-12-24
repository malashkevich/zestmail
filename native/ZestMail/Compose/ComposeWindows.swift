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
    private let from: MailboxName
    private let preferences: PreferencesModel
    private var controllers: [DraftID: ComposeWindowController] = [:]
    var onSent: (DraftID) -> Void = { _ in }

    init(store: Store, engine: SyncEngine, directory: PeopleDirectory, from: MailboxName, preferences: PreferencesModel) {
        self.store = store; self.engine = engine; self.directory = directory; self.from = from; self.preferences = preferences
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
        let model = ComposeModel(draft: draft, from: from, engine: engine, preferences: preferences) { [directory] in directory.suggest($0) }
        let controller = ComposeWindowController(model: model, after: controllers.values.first { $0.window.isKeyWindow }?.window)
        controller.onClosed = { [weak self] in self?.controllers[id] = nil }
        model.onSent = { [weak self, weak controller] in
            controller?.closeNow()
            self?.onSent(id)
        }
        model.onDiscarded = { [weak controller] in controller?.closeNow() }
        controllers[id] = controller
        controller.show()
        return model
    }

    /// Save everything and close the windows.
    func closeAll() async {
        for controller in Array(controllers.values) {
            _ = await controller.model.close()
            controller.closeNow()
        }
    }
}

/// A compose window. The window itself catches ⌘⏎: otherwise the editor would take it for a line break.
final class ComposeWindow: NSWindow {
    var onSend: () -> Void = {}
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, [36, 76].contains(event.keyCode) {
            if !event.isARepeat { onSend() }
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

    init(model: ComposeModel, after previous: NSWindow?) {
        self.model = model
        window = ComposeWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 460, height: 340)
        window.title = model.title
        window.delegate = self
        window.contentView = NSHostingView(rootView: ComposeView(model: model, actions: ComposeActions(
            send: { [weak self] in self?.send() },
            attach: { [weak self] in self?.chooseFiles() },
            discard: { [weak self] in self?.discard() },
            titleChanged: { [weak window] in window?.title = $0 })))
        window.onSend = { [weak self] in self?.send() }
        if let previous {
            window.setFrame(previous.frame, display: false)
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: previous.frame.minX + 24, y: previous.frame.maxY - 24)))
        } else {
            window.center()
        }
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        if model.startsWithBody { model.editor.focus() }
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

    /// An unfinished address becomes a token when the field loses the cursor.
    private func commitFields() {
        if window.firstResponder is NSText { window.makeFirstResponder(nil) }
    }

    func send() {
        commitFields()
        guard model.mayHaveBeenSent else { return sendAskingForSubject() }
        confirm(SendAgainQuestion.title, text: SendAgainQuestion.text, button: SendAgainQuestion.button) { [weak self] in
            // The next question needs this one's sheet to be gone.
            Task { self?.sendAskingForSubject() }
        }
    }

    private func sendAskingForSubject() {
        guard model.subject.allSatisfy(\.isWhitespace) else {
            Task { await model.send() }
            return
        }
        confirm("Send this message without a subject?", button: "Send") { [model] in Task { await model.send() } }
    }

    private func discard() {
        guard model.hasContent else {
            Task { await model.discard() }
            return
        }
        confirm("Discard this draft?", text: "You can’t undo this.", button: "Discard", isDestructive: true) { [model] in
            Task { await model.discard() }
        }
    }

    private func confirm(_ title: String, text: String = "", button: String, isDestructive: Bool = false, action: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button).hasDestructiveAction = isDestructive
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { action() } }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.beginSheetModal(for: window) { [model] in if $0 == .OK { model.attach(panel.urls) } }
    }
}
