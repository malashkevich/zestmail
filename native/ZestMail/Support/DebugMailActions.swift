#if DEBUG
import AppKit
import ZestCore
import ZestEngine
import ZestStore

// `-debug-mail-actions`: archive, spam, move, labels, restoring, deleting for good, and taking it all back with ⌘Z, by the
// keys and the mouse of the real window. Meant for the demo: with `-fake` labels, with `-fake-folders` folders.
extension DebugSupport {
    static func mailActionsScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session,
              let fake = model.environment.fakeConnector?.backend else { return check("actions: demo", false) }
        model.section = .mail
        let loaded = await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil }
        check("actions: the demo is loaded", loaded)
        session.preferences.value.afterRemoval = .next
        let scene = ActionScene(model: model, session: session, fake: fake)
        await scene.archiveAndUndo()
        await scene.spam()
        await scene.movePicker()
        await scene.labels()
        await scene.restore()
        await scene.offline()
        await scene.dragging()
        await scene.deleting()
        await scene.menu()
        await scene.narrow()
        await scene.shortcuts()
        log("DONE")
    }
}

/// While it lasts, the window says that it is key and its app that it is active.
@MainActor
struct PretendKey {
    private var replaced: [(method: Method, original: IMP)] = []

    init(_ window: NSWindow) {
        let app: NSApplication = NSApp
        for (object, selector) in [(window, #selector(getter: NSWindow.isKeyWindow)), (window, #selector(getter: NSWindow.isMainWindow)),
                                   (app, #selector(getter: NSApplication.isActive))] as [(NSObject, Selector)] {
            guard let method = class_getInstanceMethod(object_getClass(object), selector) else { continue }
            let original = method_getImplementation(method)
            let answer: @convention(block) (AnyObject) -> Bool = { asked in
                asked === object || unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(asked, selector)
            }
            replaced.append((method, method_setImplementation(method, imp_implementationWithBlock(answer))))
        }
    }

    func restore() { for item in replaced.reversed() { method_setImplementation(item.method, item.original) } }
}

@MainActor
private struct ActionScene {
    typealias Debug = DebugSupport
    let model: AppModel
    let session: MailSession
    let fake: FakeBackend

    private var list: MessageListModel { session.messageList }
    /// One row per conversation.
    private var conversations: [MessageRow] { list.sections.flatMap(\.rows) }
    private var hasLabels: Bool { session.capabilities.customLabels }

    private func id(_ role: MailboxRole) -> MailboxID? { session.sidebar.roleNodes.first { $0.role == role }?.id }

    private func press(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
        guard let window = Debug.mainWindow, let event = Debug.key(code, characters, modifiers, in: window) else { return }
        window.makeFirstResponder(nil)
        if !session.handleKey(event, in: window) { Debug.log("key \(characters) was not handled") }
    }

    private func undo() { press(6, "z", .command) }

    /// The conversation whose rows are all known by one subject.
    private func open(_ role: MailboxRole) async {
        session.search.clear()
        session.selectedMailboxID = id(role)
        _ = await Debug.wait(seconds: 10) { list.mailboxID == id(role) && list.state == .loaded }
        await Debug.pause()
    }

    private func isListed(_ subject: String) -> Bool { list.rows.contains { $0.subject == subject } }

    /// A single message with a subject of its own.
    private func victim(_ skip: Int = 0) -> MessageRow? {
        let rows = conversations.filter { row in
            row.threadMessageCount == 1 && !row.subject.isEmpty && list.rows.filter { $0.subject == row.subject }.count == 1
        }
        return rows.dropFirst(skip).first
    }

    private func isOnServer(_ subject: String, _ role: MailboxRole) async -> Bool {
        guard let mailbox = await fake.mailboxID(for: role) else { return false }
        return await fake.headers(in: mailbox).contains { $0.subject == subject }
    }

    private func select(_ row: MessageRow) async {
        session.selectedMessageID = row.id
        _ = await Debug.wait(seconds: 10) { session.reader.header?.id == row.id }
        await Debug.pause()
    }

    private func sent() async { _ = await Debug.wait(seconds: 10) { session.pendingActionCount == 0 } }

    // MARK: - Steps

    func archiveAndUndo() async {
        await open(.inbox)
        guard let row = victim() else { return Debug.check("actions: a message", false) }
        await select(row)
        Debug.snapshotWindows(named: "actions-toolbar")
        press(14, "e")
        let gone = await Debug.wait(seconds: 5) { !isListed(row.subject) && session.actionToast?.canUndo == true }
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-toast")
        Debug.check("actions: E archives, with a banner", gone && session.actionToast?.text == "Conversation archived",
                    session.actionToast?.text ?? "-")
        await sent()
        let left = await !isOnServer(row.subject, .inbox)
        undo()
        let back = await Debug.wait(seconds: 5) { isListed(row.subject) }
        await sent()
        let returned = await Debug.waitFor(seconds: 5) { await isOnServer(row.subject, .inbox) }
        Debug.check("actions: ⌘Z brings it back, on the server too", left && back && returned, "left=\(left) back=\(back) server=\(returned)")

        // A whole conversation is one action.
        let subject = "Debug conversation", sender = EmailAddress(name: "Debug Sender", email: "sender@debug.example")
        if let first = try? await fake.deliver(from: sender, subject: subject) {
            _ = try? await fake.deliver(from: sender, subject: "Re: " + subject, replyingTo: first)
        }
        let isThread = await Debug.wait(seconds: 10) { conversations.contains { $0.subject.hasSuffix(subject) && $0.threadMessageCount == 2 } }
        if let thread = conversations.first(where: { $0.subject.hasSuffix(subject) }), isThread {
            session.trash([thread.id])
            let gone = await Debug.wait(seconds: 5) { !list.rows.contains { $0.subject.hasSuffix(subject) } && session.lastUndoTitle == "Move to Trash" }
            await sent()
            let isTrashed = await isOnServer(subject, .trash), isReplyTrashed = await isOnServer("Re: " + subject, .trash)
            session.undoLastAction()
            let restored = await Debug.wait(seconds: 5) { conversations.contains { $0.subject.hasSuffix(subject) && $0.threadMessageCount == 2 } }
            await sent()
            let isBack = await isOnServer(subject, .inbox), isReplyBack = await isOnServer("Re: " + subject, .inbox)
            Debug.check("actions: a conversation goes and returns as a whole", gone && isTrashed && isReplyTrashed && restored && isBack && isReplyBack)
        } else {
            Debug.check("actions: a conversation goes and returns as a whole", false, "no conversation in the list")
        }
        // Two actions, taken back one by one.
        if let first = victim(), let second = victim(1) {
            session.archive([first.id])
            _ = await Debug.wait(seconds: 5) { !isListed(first.subject) && session.lastUndoTitle == "Archive" }
            session.trash([second.id])
            _ = await Debug.wait(seconds: 5) { !isListed(second.subject) && session.lastUndoTitle == "Move to Trash" }
            undo()
            let one = await Debug.wait(seconds: 5) { isListed(second.subject) } && !isListed(first.subject)
            undo()
            let two = await Debug.wait(seconds: 5) { isListed(first.subject) }
            Debug.check("actions: ⌘Z again takes back the one before", one && two)
        }
    }

    func spam() async {
        await open(.inbox)
        guard let row = victim() else { return Debug.check("actions: spam", false) }
        await select(row)
        press(18, "!", .shift)
        _ = await Debug.wait(seconds: 5) { !isListed(row.subject) }
        await sent()
        Debug.check("actions: ! moves to Junk", await isOnServer(row.subject, .junk))
        await open(.junk)
        _ = await Debug.wait(seconds: 10) { isListed(row.subject) }
        guard let junk = list.rows.first(where: { $0.subject == row.subject }) else { return Debug.check("actions: Junk lists it", false) }
        await select(junk)
        let actions = session.openActions
        Debug.snapshotWindows(named: "actions-junk")
        Debug.check("actions: in Junk there is Not Spam and no Archive",
                    actions?.isJunk == true && actions?.canArchive == false && actions?.canMarkJunk == false && actions?.canTrash == true)
        press(14, "e")
        await Debug.pause()
        Debug.check("actions: E does nothing in Junk", isListed(row.subject))
        press(18, "!", .shift)
        _ = await Debug.wait(seconds: 5) { !isListed(row.subject) }
        await sent()
        Debug.check("actions: ! in Junk returns it to Inbox", await isOnServer(row.subject, .inbox))
    }

    func movePicker() async {
        await open(.inbox)
        guard let row = victim() else { return Debug.check("actions: move", false) }
        await select(row)
        press(9, "v")
        _ = await Debug.wait(seconds: 3) { session.picker != nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-move")
        guard let picker = session.picker else { return Debug.check("actions: V opens the list", false) }
        let all = picker.items.map(\.path)
        // In the popover the keys go to its own field.
        let popover = NSApp.windows.first { $0.isVisible && !$0.isMailWindow && $0.firstResponder is NSText }
        Debug.check("actions: V opens the list of mailboxes, the cursor in the filter", !all.contains("Inbox") && all.contains("Work / Projects") && popover != nil, "\(all)")
        for character in "proj" {
            if let popover, let event = Debug.key(0, String(character), in: popover) { popover.sendEvent(event) }
        }
        let filtered = await Debug.wait(seconds: 3) { picker.items.map(\.path) == ["Work / Projects"] }
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-move-filter")
        Debug.check("actions: typing filters the list", filtered, "“\(picker.query)” \(picker.items.map(\.path))")
        if !filtered { picker.query = "proj" }
        if let popover, let event = Debug.key(36, "\r", in: popover) { popover.sendEvent(event) }
        let moved = await Debug.wait(seconds: 5) { !isListed(row.subject) && session.picker == nil }
        await sent()
        var onServer = false
        if let project = await fake.mailboxID(forPath: "Work/Projects") { onServer = await fake.headers(in: project).contains { $0.subject == row.subject } }
        await Debug.pause()
        Debug.check("actions: Return moves the conversation", moved && onServer, session.actionToast?.text ?? "-")
        undo()
        _ = await Debug.wait(seconds: 5) { isListed(row.subject) }
        await sent()
        Debug.check("actions: a move can be undone", await isOnServer(row.subject, .inbox))

        // From the menu of a row, the popover points at the row.
        session.pickMailbox(.move, for: [row.id], at: .row(row.id))
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-move-row")
        session.closePicker()
        await Debug.pause()
        Debug.check("actions: closing the list changes nothing", isListed(row.subject) && session.picker == nil)
    }

    func labels() async {
        await open(.inbox)
        guard let row = victim() else { return Debug.check("actions: labels", false) }
        await select(row)
        press(37, "l")
        await Debug.pause()
        guard hasLabels else { return Debug.check("actions: no labels with folders", session.picker == nil && session.openActions?.canLabel == false) }
        guard let picker = session.picker, let receipts = picker.items.first(where: { $0.path == "Receipts" }),
              let personal = picker.items.first(where: { $0.path == "Personal" }) else { return Debug.check("actions: L opens the labels", false) }
        _ = await Debug.wait(seconds: 3) { !picker.marks.isEmpty }
        let before = session.reader.header?.mailboxIDs ?? []
        let known = picker.items.allSatisfy { (picker.marks[$0.id] == .on) == before.contains($0.id) }
        if !before.contains(receipts.id) { picker.choose(receipts, stays: true) }
        if !before.contains(personal.id) { picker.choose(personal, stays: true) }
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-labels")
        await Debug.snapshotDark(named: "actions-labels-dark")
        picker.apply()
        let labeled = await Debug.wait(seconds: 5) { session.reader.header?.mailboxIDs.isSuperset(of: [receipts.id, personal.id]) == true }
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-labels-chips")
        Debug.check("actions: L ticks labels, several at once", known && labeled && isListed(row.subject), session.actionToast?.text ?? "-")
        undo()
        let undone = await Debug.wait(seconds: 5) { session.reader.header?.mailboxIDs == before }
        await sent()
        Debug.check("actions: labels can be undone", undone)
    }

    func restore() async {
        await open(.inbox)
        guard let row = victim() else { return Debug.check("actions: restore", false) }
        session.trash([row.id])
        _ = await Debug.wait(seconds: 5) { !isListed(row.subject) }
        await sent()
        await open(.trash)
        _ = await Debug.wait(seconds: 10) { isListed(row.subject) }
        guard let trashed = list.rows.first(where: { $0.subject == row.subject }) else { return Debug.check("actions: Trash lists it", false) }
        await select(trashed)
        Debug.snapshotWindows(named: "actions-trash")
        let actions = session.openActions
        Debug.check("actions: Trash offers Move to Inbox, not Archive or Spam", actions?.canRestore == true && actions?.canArchive == false && actions?.canMarkJunk == false)
        session.restoreSelected()
        _ = await Debug.wait(seconds: 5) { !isListed(row.subject) }
        await sent()
        Debug.check("actions: restored to Inbox", await isOnServer(row.subject, .inbox))
    }

    /// Without a network: the action and its undo cancel out before anything is sent.
    func offline() async {
        await open(.inbox)
        guard let row = victim() else { return Debug.check("actions: offline", false) }
        await fake.setPersistentFailure(.offline)
        let before = await fake.appliedMutations().count
        session.markJunk([row.id])
        let gone = await Debug.wait(seconds: 5) { !isListed(row.subject) && session.lastUndoTitle == "Mark as Spam" }
        try? await Task.sleep(for: .milliseconds(500))
        session.undoLastAction()
        let back = await Debug.wait(seconds: 5) { isListed(row.subject) }
        await fake.clearFailures()
        session.networkBecameAvailable()
        await sent()
        let isHome = await isOnServer(row.subject, .inbox), after = await fake.appliedMutations().count
        Debug.check("actions: works offline, and undo too", gone && back && isHome, "requests: \(after - before)")
    }

    /// The first row of the list, dragged with the mouse to a mailbox of the sidebar.
    func dragging() async {
        await open(.inbox)
        guard let window = Debug.mainWindow, let content = window.contentView,
              let target = session.sidebar.userNodes.first(where: { $0.title == "Receipts" })?.id, let goal = session.drag.center(of: target) else {
            return Debug.check("actions: drag", false, "no row in the sidebar")
        }
        session.selectedMessageID = nil
        // A window in the background takes no drag, and the check must not take the keyboard from whoever is at the Mac.
        let status = PretendKey(window)
        defer { status.restore() }
        await Debug.pause()
        func send(_ type: NSEvent.EventType, _ point: CGPoint) async {
            let location = NSPoint(x: point.x, y: content.bounds.height - point.y)
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseUp ? 0 : 1) else { return }
            window.sendEvent(event)
            try? await Task.sleep(for: .milliseconds(40))
        }
        func drag(to end: CGPoint, midway: () async -> Void) async {
            let start = CGPoint(x: goal.x + 330, y: Debug.firstRowY)
            await send(.leftMouseDown, start)
            for step in 1...8 {
                let share = CGFloat(step) / 8
                await send(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * share, y: start.y + (end.y - start.y) * share))
            }
            await midway()
            await send(.leftMouseUp, end)
        }
        // The first click in a window that has just become key only brings it forward. This one is on the empty reader.
        let empty = CGPoint(x: content.bounds.width / 2 + 60, y: content.bounds.height - 60)
        await send(.leftMouseDown, empty)
        await send(.leftMouseUp, empty)
        await Debug.pause()
        var load: MailDrag.Load?, isAimed = false
        // Inbox itself takes nothing.
        if let inbox = id(.inbox).flatMap(session.drag.center(of:)) {
            let count = list.rows.count
            await drag(to: inbox) { load = session.drag.load; isAimed = session.drag.target != nil }
            await Debug.pause()
            Debug.check("actions: a row can be picked up; its own mailbox does not take it", load != nil && !isAimed && list.rows.count == count
                        && session.drag.load == nil, load?.title ?? "-")
        }
        let row = CGPoint(x: goal.x + 330, y: Debug.firstRowY)
        await send(.leftMouseDown, row)
        await send(.leftMouseUp, row)
        let isOpened = await Debug.wait(seconds: 3) { session.selectedMessageID != nil }
        Debug.check("actions: a click on a row still opens it", isOpened && session.drag.load == nil)
        session.selectedMessageID = nil
        // It goes to Seen first; another row is in its place then.
        try? await Task.sleep(for: Motion.settleDelay + .milliseconds(600))
        await drag(to: goal) {
            load = session.drag.load; isAimed = session.drag.target == target
            await Debug.pause()
            Debug.snapshotWindows(named: "actions-drag")
        }
        guard let load else { return Debug.check("actions: drag to the sidebar", false, "nothing was picked up") }
        let gone = await Debug.wait(seconds: 5) { !list.rows.contains { load.messages.contains($0.id) } }
        await sent()
        Debug.check("actions: dropped on a mailbox, it moves there", isAimed && gone, session.actionToast?.text ?? "-")
        undo()
        _ = await Debug.wait(seconds: 5) { list.rows.contains { load.messages.contains($0.id) } }
        await sent()
    }

    func deleting() async {
        await open(.trash)
        guard let row = victim(), let node = id(.trash).flatMap(session.sidebar.node(for:)) else { return Debug.check("actions: Trash has mail", false) }
        await select(row)
        press(51, "\u{7F}")
        await Debug.pause()
        guard session.capabilities.deletesPermanently else {
            Debug.snapshotWindows(named: "actions-trash-notice")
            session.askToEmpty(node)
            return Debug.check("actions: nothing is deleted for good where the server does not allow it",
                               session.deletionQuestion == nil && !session.canEmpty(node) && session.notice != nil && isListed(row.subject))
        }
        let isAsked = session.deletionQuestion != nil && isListed(row.subject)
        Debug.snapshotWindows(named: "actions-delete-question")
        guard let question = session.deletionQuestion else { return Debug.check("actions: ⌫ in Trash asks", false) }
        session.confirmDeletion(question)
        let gone = await Debug.wait(seconds: 5) { !isListed(row.subject) }
        await sent()
        let kept = await isOnServer(row.subject, .trash)
        Debug.check("actions: ⌫ in Trash asks, then deletes for good", isAsked && gone && !kept)
        await Debug.pause()
        for role in [MailboxRole.trash, .junk] {
            await open(role)
            guard let node = id(role).flatMap(session.sidebar.node(for:)) else { continue }
            session.askToEmpty(node)
            let question = session.deletionQuestion
            await Debug.pause()
            Debug.snapshotWindows(named: "actions-empty-\(role.rawValue)")
            if let question { session.confirmDeletion(question) }
            let isEmpty = await Debug.wait(seconds: 10) { list.rows.isEmpty && session.emptying.isEmpty }
            var left = -1
            if let mailbox = await fake.mailboxID(for: role) { left = await fake.headers(in: mailbox).count }
            await Debug.pause()
            Debug.snapshotWindows(named: "actions-emptied-\(role.rawValue)")
            Debug.check("actions: \(node.title) is emptied", isEmpty && left == 0, "left \(left), \(session.actionToast?.text ?? "-")")
        }
    }

    /// The menu bar offers the same, by the state of the open message.
    func menu() async {
        func titles() -> [String] {
            let menu = NSApp.mainMenu?.items.first { $0.title == "Message" }?.submenu
            menu.map { $0.delegate?.menuNeedsUpdate?($0) }
            menu?.update()
            return menu?.items.filter { !$0.isSeparatorItem }.map { "\($0.title)\($0.badge?.stringValue.map { " [\($0)]" } ?? "")\($0.isEnabled ? "" : " (off)")" } ?? []
        }
        await open(.inbox)
        if let row = victim() { await select(row) }
        let inInbox = titles()
        await open(.junk)
        let inJunk = titles()
        Debug.check("actions: the Message menu", ["Archive", "Move to Trash", "Mark as Spam", "Move to…", "Flag"].allSatisfy { title in
            inInbox.contains { $0.hasPrefix(title) && !$0.hasSuffix("(off)") }
        }, "\(inInbox) | nothing selected: \(inJunk)")
    }

    func narrow() async {
        guard let window = Debug.mainWindow else { return }
        await open(.inbox)
        if let row = victim() { await select(row) }
        let frame = window.frame
        window.setContentSize(NSSize(width: 950, height: 600))
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-narrow")
        press(37, "l")
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-narrow-labels")
        Debug.check("actions: L works without its button", hasLabels == (session.picker != nil))
        session.closePicker()
        window.setFrame(frame, display: true)
        await Debug.pause()
        await Debug.snapshotDark(named: "actions-dark")
    }

    func shortcuts() async {
        guard let main = Debug.mainWindow, let comma = Debug.key(43, ",", .command, in: main) else { return }
        model.settingsPane = .shortcuts
        _ = NSApp.mainMenu?.performKeyEquivalent(with: comma)
        let opened = await Debug.wait(seconds: 5) { Debug.settingsWindow != nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "actions-shortcuts")
        Debug.check("actions: the shortcuts page", opened)
        Debug.settingsWindow?.close()
    }
}
#endif
