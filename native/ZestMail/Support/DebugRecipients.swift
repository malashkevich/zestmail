#if DEBUG
import AppKit
import ZestCore
import ZestEngine
import ZestStore

// `-debug-recipients`: the recipient field by the keyboard, the banner of a slow sending, the domains HubSpot is not shown for.
// For the demo (`-fake`).
extension DebugSupport {
    static func recipientsScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session,
              let fake = model.environment.fakeConnector?.mailboxes.first?.backend else { return check("recipients: demo", false) }
        model.section = .mail
        NSApp.appearance = NSAppearance(named: .aqua)
        NSApp.activate()
        _ = await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil }
        await recipients(session: session)
        await slowSending(session: session, fake: fake)
        await hiddenDomains(model: model, session: session, fake: fake)
        NSApp.appearance = nil
        log("DONE")
    }

    private static func pause(_ milliseconds: Int = 250) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    private static func type(_ text: String, in window: NSWindow) {
        (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private static func press(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) {
        guard let event = key(code, characters, modifiers, in: window) else { return }
        if !modifiers.contains(.command) || !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }

    /// - Parameter point: from the top left corner of the window.
    private static func click(_ point: CGPoint, in window: NSWindow) async {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x, y: window.frame.height - point.y), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            NSApp.postEvent(event, atStart: false)
            await pause(60)
        }
    }

    /// The system has child windows of its own there, such as the mark of the input language.
    private static func suggestions(of window: NSWindow) -> NSWindow? {
        window.childWindows?.first { $0.styleMask.contains(.nonactivatingPanel) && $0.contentView?.acceptsFirstMouse(for: nil) == true }
    }

    private static func inputs(in view: NSView?) -> [RecipientInput] {
        guard let view else { return [] }
        return (view as? RecipientInput).map { [$0] } ?? view.subviews.flatMap(inputs)
    }

    private static func recipients(session: MailSession) async {
        session.compose()
        _ = await wait(seconds: 10) { session.composers.debugControllers.first?.model.editor.isReady == true }
        guard let controller = session.composers.debugControllers.first, let field = inputs(in: controller.window.contentView).first,
              let entry = field.entry else { return check("recipients: a new message", false) }
        let window = controller.window, model = controller.model
        await pause()
        check("recipients: a new message starts with the address", field.currentEditor() != nil && field.currentEditor() === window.firstResponder,
              "\(window.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "nobody")")
        if field.currentEditor() == nil { window.makeFirstResponder(field) }

        type("pri", in: window)
        await pause()
        let panel = suggestions(of: window)
        check("recipients: suggestions", entry.options.first?.name == "Priya Raman" && entry.highlighted == 0 && panel?.isVisible == true
              && panel?.isKeyWindow == false && window.firstResponder === field.currentEditor(), "key=\(window.isKeyWindow) \(entry.options.map(\.email))")
        snapshotWindows(named: "recipients-suggestions")
        press(36, "\r", in: window)
        await pause()
        check("recipients: ⏎ takes the suggestion", model.to.map(\.displayName) == ["Priya Raman"] && field.stringValue.isEmpty && panel?.isVisible == false,
              "text=\(field.stringValue) others=\(window.childWindows?.map { String(describing: Swift.type(of: $0)) } ?? [])")

        type("\"Last, First\" <last@debug.example>, new@debug.example,", in: window)
        await pause()
        check("recipients: a comma divides, but not inside a name", model.to.dropFirst().map(\.email) == ["last@debug.example", "new@debug.example"]
              && model.to[1].name == "Last, First" && field.stringValue.isEmpty, "\(model.to)")
        type("nobody at all", in: window)
        press(48, "\t", in: window)
        await pause()
        check("recipients: ⇥ takes the text and goes on", model.to.last?.email == "nobody at all" && field.currentEditor() == nil
              && window.firstResponder is NSText, "\(model.to.map(\.email))")
        snapshotWindows(named: "recipients")
        await snapshotDark(named: "recipients-dark")

        window.makeFirstResponder(field)
        press(51, "\u{7f}", in: window)
        let isChosen = entry.selected == [3] && model.to.count == 4
        await pause()
        snapshotWindows(named: "recipients-chosen")
        press(51, "\u{7f}", in: window)
        check("recipients: ⌫ chooses, then removes", isChosen && model.to.count == 3 && entry.selected.isEmpty)
        press(123, "\u{F702}", in: window)
        press(123, "\u{F702}", in: window)
        let walked = entry.selected == [1]
        press(0, "a", .command, in: window)
        check("recipients: ← and ⌘A choose chips", walked && entry.selected.count == 3, "\(entry.selected)")
        type("x", in: window)
        check("recipients: typing lets the chips go", entry.selected.isEmpty && model.to.count == 3)
        entry.type("")
        entry.edit(2)
        await pause()
        check("recipients: a chip is edited as text", model.to.count == 2 && field.stringValue == "new@debug.example", field.stringValue)
        window.makeFirstResponder(nil)
        await pause()

        window.makeFirstResponder(field)
        type("zo", in: window)
        await pause()
        if let panel = suggestions(of: window) { await click(CGPoint(x: 120, y: 26), in: panel) }
        await pause()
        check("recipients: a click takes a suggestion", model.to.last?.name == "Zoë Brontë" && field.currentEditor() != nil && field.stringValue.isEmpty,
              "\(model.to.map(\.displayName))")
        window.makeFirstResponder(nil)
        if NSApp.isActive {
            // The name of the first chip: the row "To" is under the title bar and "From".
            await click(CGPoint(x: 130, y: 89), in: window)
            await pause(500)
            check("recipients: a click chooses a chip", entry.selected == [0] && field.currentEditor() != nil, "\(entry.selected)")
        } else {
            // The first click in a window of an app that is not the active one only brings it forward.
            log("SKIP recipients: a click chooses a chip: another app is in front")
        }
        entry.remove(model.to.count - 1)
        window.makeFirstResponder(nil)
        model.to += ["Maya Johnson", "José Álvarez", "Иван Петров", "Lena Fischer", "山田太郎", "Chen Wei"].enumerated().map {
            EmailAddress(name: $1, email: "person\($0)@debug.example")
        }
        await pause(400)
        snapshotWindows(named: "recipients-many")
        await model.discard()
        _ = await wait(seconds: 5) { session.composers.isEmpty }
    }

    /// The server takes longer than the banner used to live.
    private static func slowSending(session: MailSession, fake: FakeBackend) async {
        session.compose()
        _ = await wait(seconds: 10) { session.composers.debugControllers.first?.model.editor.isReady == true }
        guard let controller = session.composers.debugControllers.first else { return check("sending: a message", false) }
        controller.model.to = [EmailAddress(name: "Ann", email: "ann@debug.example")]
        controller.model.subject = "Debug slow"
        await controller.model.editor.insert("<p>Hello</p>")
        let usual = session.preferences.value.undoSendDelay
        session.preferences.value.undoSendDelay = AppPreferences.undoSendDelays.min() ?? usual
        await fake.setDelay(.seconds(4))
        controller.send()
        let isQueued = await wait(seconds: 10) { if case .queued = session.toast { session.composers.isEmpty } else { false } }
        await pause(400)
        snapshotWindows(named: "sending-undo")
        let isSending = await wait(seconds: 15) { if case .sending = session.toast { true } else { false } }
        await pause(2500)
        let stays = if case .sending = session.toast { true } else { false }
        snapshotWindows(named: "sending")
        let isSent = await wait(seconds: 20) { session.toast == .sent }
        await pause(400)
        snapshotWindows(named: "sending-sent")
        await fake.setDelay(.zero)
        session.preferences.value.undoSendDelay = usual
        check("sending: the banner stays until the message is sent", isQueued && isSending && stays && isSent,
              "queued=\(isQueued) sending=\(isSending) stays=\(stays) sent=\(isSent)")
        check("sending: then it goes", await wait(seconds: 5) { session.toast == nil })
    }

    private static func hiddenDomains(model: AppModel, session: MailSession, fake: FakeBackend) async {
        guard let hubspot = session.hubspot, let server = model.environment.fakeHubspot else { return check("domains: HubSpot", false) }
        let own = String(session.email.split(separator: "@").last ?? "")
        let colleague = EmailAddress(name: "Grace Hopper", email: "grace@\(own)"), customer = EmailAddress(name: "Priya Raman", email: "priya@northwind.example")
        _ = try? await fake.deliver(from: colleague, subject: "Debug internal", text: "Lunch?")
        _ = try? await fake.deliver(from: customer, subject: "Debug customer", text: "Hello")
        func row(_ subject: String) -> MessageRow? { session.messageList.rows.first { $0.subject == subject } }
        guard await wait(seconds: 20, { row("Debug internal") != nil && row("Debug customer") != nil }), let inside = row("Debug internal"),
              let outside = row("Debug customer") else { return check("domains: messages", false) }
        session.selectedMessageID = outside.id
        await pause(500)
        if !hubspot.isPanelShown { hubspot.toggle() }
        let isShown = await wait(seconds: 5) { hubspot.isPanelShown && hubspot.selected?.email == customer.email && hubspot.person != .loading }
        await pause(1000)
        let requests = server.requests.count
        session.selectedMessageID = inside.id
        await pause(1000)
        snapshotWindows(named: "domains-colleague")
        check("domains: no HubSpot for the user's own company", isShown && hubspot.hiddenDomains == [own] && !hubspot.isPanelShown && !hubspot.isOffered
              && server.requests.count == requests, "shown=\(isShown) hidden=\(hubspot.hiddenDomains) requests=\(server.requests.count - requests)")
        session.selectedMessageID = outside.id
        let isBack = await wait(seconds: 5) { hubspot.isPanelShown && hubspot.selected?.email == customer.email }
        await pause(500)
        snapshotWindows(named: "domains-customer")
        hubspot.setHiddenDomains([own, "northwind.example"])
        await pause()
        let isHidden = !hubspot.isPanelShown
        hubspot.setHiddenDomains([])
        session.selectedMessageID = inside.id
        let isShownForAll = await wait(seconds: 5) { hubspot.isPanelShown && hubspot.selected?.email == colleague.email }
        check("domains: the list decides", isBack && isHidden && isShownForAll, "back=\(isBack) hidden=\(isHidden) all=\(isShownForAll)")

        hubspot.setHiddenDomains([own, "northwind.example"])
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        if let menu = NSApp.mainMenu?.items.first?.submenu, let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) { menu.performActionForItem(at: index) }
        await pause(800)
        if let window = NSApp.windows.first(where: { $0.isVisible && !before.contains(ObjectIdentifier($0)) }) {
            _ = await openSettings(.accounts, in: window)
            await pause(500)
            snapshotWindows(named: "domains-settings")
            window.close()
        } else { check("domains: settings", false) }
        hubspot.setHiddenDomains([own])
    }
}
#endif
