#if DEBUG
import AppKit
import ZestCore
import ZestEngine
import ZestStore

// `-debug-selection`: choosing several conversations with the keys and the mouse of the real window, actions on them and one
// undo for all, "Mark All as Read", and the command palette. Meant for the demo: `-fake` (labels), `-fake-folders` (folders),
// and with `-fake-accounts` the part about several mailboxes.
extension DebugSupport {
    static func selectionScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session else { return check("selection: demo", false) }
        NSApp.appearance = NSAppearance(named: .aqua)
        model.section = .mail
        let loaded = await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil }
        check("selection: the demo is loaded", loaded)
        guard let window = mainWindow else { return check("selection: a window", false) }
        // Keys and clicks reach a window in the background only if it takes itself for the key one.
        let status = PretendKey(window)
        defer { status.restore() }
        if ProcessInfo.processInfo.arguments.contains("-fake-accounts") {
            await SelectionScene(model: model, session: session, fake: nil, window: window).accounts()
            return log("DONE")
        }
        guard let fake = model.environment.fakeConnector?.backend else { return check("selection: demo server", false) }
        session.preferences.value.afterRemoval = .next
        let scene = SelectionScene(model: model, session: session, fake: fake, window: window)
        await scene.mouse()
        await scene.keys()
        await scene.updates(fake)
        await scene.marks()
        await scene.moves(fake)
        await scene.later(fake)
        await scene.offline(fake)
        await scene.pickers()
        await scene.dragging()
        await scene.search()
        await scene.menus()
        await scene.markAllRead(fake)
        await scene.palette()
        await scene.everything(fake)
        await scene.deleting(fake)
        await scene.shortcuts()
        log("DONE")
    }
}

@MainActor
private struct SelectionScene {
    typealias Debug = DebugSupport
    let model: AppModel
    let session: MailSession
    let fake: FakeBackend?
    let window: NSWindow

    private var list: MessageListModel { session.messageList }
    private var count: Int { session.selection.count }

    private func id(_ role: MailboxRole) -> MailboxID? { session.sidebar.roleNodes.first { $0.role == role }?.id }

    private func open(_ role: MailboxRole) async {
        session.search.clear()
        session.selectedMailboxID = id(role)
        session.resetSelection()
        session.selectedMessageID = nil
        _ = await Debug.wait(seconds: 10) { list.mailboxID == id(role) && list.state == .loaded }
        await Debug.pause()
    }

    /// As the window itself gets it: `MailSession.handleKey` first, then the focused list.
    private func press(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
        guard let event = Debug.key(code, characters, modifiers, in: window) else { return }
        window.makeFirstResponder(nil)
        if !session.handleKey(event, in: window) { Debug.log("key \(characters) was not handled") }
    }

    private func click(_ point: CGPoint, _ modifiers: NSEvent.ModifierFlags = []) async {
        guard let content = window.contentView else { return }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let location = NSPoint(x: point.x, y: content.bounds.height - point.y)
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseUp ? 0 : 1) else { return }
            // Through the queue: the row asks for the current event.
            NSApp.postEvent(event, atStart: false)
            try? await Task.sleep(for: .milliseconds(40))
        }
        await Debug.pause()
    }

    /// x of the message list.
    private var listX: CGFloat? { id(.inbox).flatMap(session.drag.center(of:)).map { $0.x + 330 } }

    private func sent() async { _ = await Debug.wait(seconds: 20) { session.pendingActionCount == 0 } }

    private func onServer(_ role: MailboxRole) async -> Int {
        guard let fake, let mailbox = await fake.mailboxID(for: role) else { return 0 }
        return await fake.headers(in: mailbox).count
    }

    /// Chooses the first rows with X and ⇧↓.
    private func choose(_ number: Int) {
        press(7, "x")
        for _ in 1..<number { press(125, "\u{F701}", .shift) }
    }

    private struct Look: Equatable { var id: MessageID; var isRead: Bool; var isFlagged: Bool }
    private var looks: [Look] { list.rows.map { Look(id: $0.id, isRead: $0.isRead, isFlagged: $0.isFlagged) } }

    // MARK: - Choosing

    func mouse() async {
        await open(.inbox)
        guard let x = listX else { return Debug.check("selection: the list", false) }
        await click(CGPoint(x: window.contentView!.bounds.width / 2 + 60, y: window.contentView!.bounds.height - 60))
        await click(CGPoint(x: x, y: Debug.firstRowY))
        let isOpen = session.selectedMessageID != nil && !session.hasSelection
        await click(CGPoint(x: x, y: Debug.firstRowY + 2 * Debug.rowHeight), .command)
        Debug.check("selection: ⌘-click adds to the open conversation, and none is open", isOpen && count == 2 && session.selectedMessageID == nil, "open=\(isOpen) \(count)")
        await click(CGPoint(x: x, y: Debug.firstRowY + 4.5 * Debug.rowHeight), .shift)
        let range = count
        _ = await Debug.wait(seconds: 3) { session.reader.header == nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-mouse")
        await Debug.snapshotDark(named: "selection-mouse-dark")
        // A chosen row of the second section, whether or not the conversation that was open has left the first one by now.
        await click(CGPoint(x: x, y: Debug.firstRowY + 3.6 * Debug.rowHeight), .command)
        Debug.check("selection: ⇧-click takes a range, ⌘-click removes one", range >= 3 && count == range - 1, "\(range) → \(count)")
        await click(CGPoint(x: x, y: Debug.firstRowY))
        Debug.check("selection: a plain click ends it and opens", !session.hasSelection && session.selectedMessageID != nil)
    }

    func keys() async {
        await open(.inbox)
        let order = session.displayOrder
        press(7, "x")
        let one = count == 1 && session.isPicked(order[0])
        press(125, "\u{F701}", .shift); press(125, "\u{F701}", .shift)
        let three = count == 3
        press(126, "\u{F700}", .shift)
        let two = count == 2
        press(38, "j"); press(38, "j")
        let moved = count == 2 && session.cursorID == order[3] && session.selectedMessageID == nil
        press(7, "x")
        Debug.check("selection: X, ⇧↓, ⇧↑, J", one && three && two && moved && count == 3 && session.isPicked(order[3]), "\(one) \(three) \(two) \(moved) \(count)")
        press(0, "a", .command)
        Debug.check("selection: ⌘A takes every row on the screen", count == order.count, "\(count) of \(order.count)")
        press(53, "\u{1B}")
        Debug.check("selection: Esc clears", !session.hasSelection && session.selectedMessageID == nil)
        session.resetSelection()
        choose(2)
        session.selectAdjacentMessage(1)
        Debug.check("selection: a plain arrow opens the neighbour", !session.hasSelection && session.selectedMessageID == order[2])
        choose(2)
        await open(.sent)
        Debug.check("selection: another mailbox starts without one", !session.hasSelection)
    }

    func updates(_ fake: FakeBackend) async {
        await open(.inbox)
        choose(3)
        let before = session.selection.ids
        _ = try? await fake.deliver(subject: "Arrived while choosing")
        let arrived = await Debug.wait(seconds: 10) { list.rows.contains { $0.subject == "Arrived while choosing" } }
        Debug.check("selection: new mail does not disturb it", arrived && session.selection.ids == before && before.count == 3)
        // Archived on the phone: a conversation of one message, so that its row goes.
        session.clearSelection()
        guard let row = list.sections.flatMap(\.rows).first(where: { $0.subject == "Arrived while choosing" }),
              let other = session.displayOrder.first(where: { $0 != row.id }), let inbox = await fake.mailboxID(for: .inbox),
              let remote = await fake.headers(in: inbox).first(where: { $0.subject == row.subject })?.id, let trash = await fake.mailboxID(for: .trash) else {
            return Debug.check("selection: what leaves the list leaves it", false)
        }
        session.toggleSelection(row.id)
        session.toggleSelection(other)
        _ = try? await fake.remoteMove(remote, to: trash)
        let left = await Debug.wait(seconds: 10) { count == 1 && session.isPicked(other) }
        Debug.check("selection: what leaves the list leaves it", left, "\(count)")
        session.clearSelection()
    }

    // MARK: - Actions

    func marks() async {
        await open(.inbox)
        let before = looks
        // Unread and read, flagged and not.
        let rows = session.displayOrder.compactMap { id in list.conversation(of: id) }
        guard let unread = rows.first(where: { !$0.row.isRead }), let read = rows.first(where: \.row.isRead) else { return Debug.check("selection: marks", false) }
        session.toggleSelection(unread.row.id)
        session.toggleSelection(read.row.id)
        press(1, "s")
        _ = await Debug.wait(seconds: 5) { session.marks.hasFlagged && !session.marks.hasUnflagged }
        let flagged = session.marks.hasFlagged && !session.marks.hasUnflagged, flagToast = session.actionToast?.text
        press(32, "u")
        _ = await Debug.wait(seconds: 5) { !session.marks.hasUnread }
        let allRead = !session.marks.hasUnread
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-marks")
        Debug.check("selection: U and S mark a mixed selection as one", flagged && allRead && count == 2, "\(flagToast ?? "-") | \(session.actionToast?.text ?? "-")")
        press(6, "z", .command)
        _ = await Debug.wait(seconds: 5) { session.marks.hasUnread }
        press(6, "z", .command)
        let same = await Debug.wait(seconds: 5) { looks == before }
        await sent()
        Debug.check("selection: ⌘Z gives every message its own marks back", same && looks == before)
        session.clearSelection()
    }

    func moves(_ fake: FakeBackend) async {
        await open(.inbox)
        let before = list.rows.map(\.id), atServer = await onServer(.inbox)
        choose(3)
        let messages = session.selectedTargets?.messages.count ?? 0
        await fake.resetCallCounts()
        press(14, "e")
        let gone = await Debug.wait(seconds: 5) { !session.hasSelection && session.actionToast?.text == "3 conversations archived" }
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-archived")
        await sent()
        let calls = await fake.callCount(.apply), left = await onServer(.inbox) == atServer - messages
        Debug.check("selection: E archives all, with one banner and one request", gone && left && calls == 1 && session.selectedMessageID == nil,
                    "\(session.actionToast?.text ?? "-"), \(calls) requests, gone \(gone), on the server \(left), open \(session.selectedMessageID != nil)")
        press(6, "z", .command)
        let back = await Debug.wait(seconds: 5) { list.rows.map(\.id) == before }
        await sent()
        Debug.check("selection: one ⌘Z brings all back", back, "\(list.rows.count) of \(before.count)")

        // The menu of a row: all of the selection if the row is in it, otherwise the row.
        choose(3)
        let order = session.displayOrder
        let inside = session.targets(of: order[1]), outside = session.targets(of: order[4])
        Debug.check("selection: a row's menu is about the selection only inside it", inside.conversations == 3 && outside.conversations == nil && outside.messages == [order[4]])
        session.trash(outside.messages, conversations: outside.conversations)
        let kept = await Debug.wait(seconds: 5) { !list.rows.contains { $0.id == order[4] } }
        Debug.check("selection: an action on another row leaves it alone", kept && count == 3)
        session.undoLastAction()
        await sent()
        session.clearSelection()
    }

    /// Snoozing, muting and blocking take the whole selection, by key and by command; each is one step to undo.
    func later(_ fake: FakeBackend) async {
        await open(.inbox)
        let before = list.rows.map(\.id)
        func run(_ id: String) {
            guard let context = CommandContext(model), CommandRegistry.command(id).isEnabled(context) else { return Debug.log("command \(id) is off") }
            CommandRegistry.command(id).perform(in: model)
        }
        choose(2)
        let messages = Set(session.selectedTargets?.messages ?? [])
        press(4, "h")
        let request = session.laterRequest
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-snooze")
        session.laterRequest = nil
        Debug.check("selection: H asks once for all", request?.kind == .snooze && request?.conversations == 2 && Set(request?.messages ?? []) == messages
                    && messages.count >= 2, "\(request?.conversations ?? -1), \(request?.messages.count ?? -1) of \(messages.count)")
        guard let request else { return }
        session.snooze(request.messages, until: Date().addingTimeInterval(86_400), conversations: request.conversations)
        let isAway = await Debug.wait(seconds: 5) { messages.isDisjoint(with: list.rows.map(\.id)) }
        _ = await Debug.wait(seconds: 3) { session.actionToast?.text.contains("snoozed") == true }
        let toast = session.actionToast?.text
        await sent()
        run("go.snoozed")
        _ = await Debug.wait(seconds: 5) { list.mailboxID == session.sidebar.snoozedID && messages.isSubset(of: list.rows.map(\.id)) }
        await Debug.pause()
        choose(2)
        let canWake = session.canUnsnoozeSelected && count == 2
        run("message.unsnooze")
        await open(.inbox)
        let isBack = await Debug.wait(seconds: 10) { list.rows.map(\.id) == before }
        Debug.check("selection: snoozed together, and back from Snoozed", isAway && canWake && isBack, "\(isAway) \(canWake) \(isBack) \(toast ?? "-")")
        await sent()

        choose(2)
        press(46, "m")
        let isMuted = await Debug.wait(seconds: 5) { messages.isDisjoint(with: list.rows.map(\.id)) && session.screening.mutedThreads.count == 2 }
        press(6, "z", .command)
        let isUnmuted = await Debug.wait(seconds: 5) { list.rows.map(\.id) == before && session.screening.mutedThreads.isEmpty }
        Debug.check("selection: M mutes all, ⌘Z brings them back", isMuted && isUnmuted, "\(isMuted) \(isUnmuted)")
        session.clearSelection()

        let rows = session.displayOrder.compactMap { list.conversation(of: $0)?.row }.filter { session.senderKey($0.from.first) != nil }
        if let first = rows.first, let second = rows.first(where: { session.senderKey($0.from.first) != session.senderKey(first.from.first) }) {
            session.toggleSelection(first.id)
            session.toggleSelection(second.id)
            run("message.block")
            _ = await Debug.wait(seconds: 3) { session.screening.question != nil }
            var keys = 0
            if case let .cleanUp(senders, _) = session.screening.question { keys = senders.count }
            session.screening.question = nil
            Debug.check("selection: every sender is asked about", keys == 2, "\(keys)")
        } else { Debug.check("selection: every sender is asked about", false) }
        session.clearSelection()

        // Where rows cannot be chosen, nothing is.
        session.show(.reminders)
        let place = session.place
        session.selectAllRows()
        let isPlace = place == .reminders && !session.hasSelection
        session.openScreener()
        session.selectAllRows()
        Debug.check("selection: none in Reminders and in the Screener, one list at a time", isPlace && session.isShowingScreener && session.place == nil && !session.hasSelection
                    && CommandContext(model).map { !CommandRegistry.command("list.search").isShown($0) } == true)
        await sent()
        await open(.inbox)
    }

    func offline(_ fake: FakeBackend) async {
        await open(.inbox)
        let before = list.rows.map(\.id)
        await fake.setPersistentFailure(.offline)
        choose(4)
        press(51, "\u{7F}")
        let gone = await Debug.wait(seconds: 5) { session.actionToast?.text == "4 conversations moved to Trash" && list.rows.count < before.count }
        let queued = await Debug.wait(seconds: 5) { session.pendingActionCount >= 4 }
        press(6, "z", .command)
        let back = await Debug.wait(seconds: 5) { list.rows.map(\.id) == before }
        await fake.clearFailures()
        session.networkBecameAvailable()
        await sent()
        Debug.check("selection: offline it waits, and undo works", gone && queued && back && list.rows.map(\.id) == before, session.actionToast?.text ?? "-")
    }

    func pickers() async {
        await open(.inbox)
        choose(3)
        press(9, "v")
        _ = await Debug.wait(seconds: 3) { session.picker != nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-move")
        Debug.check("selection: V is about all of them", session.picker?.conversations == 3)
        session.closePicker()
        await Debug.pause()
        if session.capabilities.customLabels {
            press(37, "l")
            _ = await Debug.wait(seconds: 3) { session.picker?.marks.isEmpty == false }
            await Debug.pause()
            Debug.snapshotWindows(named: "selection-labels")
            Debug.check("selection: L opens the labels of all", session.picker?.conversations == 3 && count == 3)
            session.closePicker()
            await Debug.pause()
        }
        session.clearSelection()
    }

    func dragging() async {
        await open(.inbox)
        guard let content = window.contentView, let x = listX, let target = session.sidebar.userNodes.first(where: { $0.title == "Receipts" })?.id,
              let goal = session.drag.center(of: target) else { return Debug.check("selection: drag", false) }
        let before = list.rows.map(\.id)
        choose(2)
        await Debug.pause()
        func send(_ type: NSEvent.EventType, _ point: CGPoint) async {
            guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x, y: content.bounds.height - point.y), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
            window.sendEvent(event)
            try? await Task.sleep(for: .milliseconds(40))
        }
        let start = CGPoint(x: x, y: Debug.firstRowY)
        await send(.leftMouseDown, start)
        for step in 1...8 {
            let share = CGFloat(step) / 8
            await send(.leftMouseDragged, CGPoint(x: start.x + (goal.x - start.x) * share, y: start.y + (goal.y - start.y) * share))
        }
        let load = session.drag.load
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-drag")
        await send(.leftMouseUp, goal)
        let gone = await Debug.wait(seconds: 5) { !session.hasSelection && list.rows.count < before.count }
        Debug.check("selection: dragging one row takes all", load?.conversations == 2 && gone, "\(load?.title ?? "-") | \(session.actionToast?.text ?? "-")")
        session.undoLastAction()
        _ = await Debug.wait(seconds: 5) { list.rows.map(\.id) == before }
        await sent()
    }

    func search() async {
        await open(.inbox)
        choose(2)
        session.searchAllMail("the")
        let found = await Debug.wait(seconds: 10) { session.search.results.count > 2 }
        Debug.check("selection: a search starts without one", found && !session.hasSelection, "\(session.search.results.count) results")
        choose(2)
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-search")
        Debug.check("selection: messages found can be chosen", count == 2 && session.pickedRows.count == 2 && session.selectedTargets?.messages.count == 2)
        // The list handles Esc itself, the selection goes before the search.
        session.closeMessage()
        Debug.check("selection: closing keeps the search", !session.hasSelection && session.search.isActive)
        session.search.clear()
    }

    func menus() async {
        func titles() -> [String] {
            let menu = NSApp.mainMenu?.items.first { $0.title == "Message" }?.submenu
            menu.map { $0.delegate?.menuNeedsUpdate?($0) }
            menu?.update()
            return menu?.items.map { $0.isSeparatorItem ? "—" : "\($0.title)\($0.badge?.stringValue.map { " [\($0)]" } ?? "")\($0.isEnabled ? "" : " (off)")" } ?? []
        }
        await open(.inbox)
        choose(3)
        await Debug.pause()
        let titles = titles()
        Debug.check("selection: the Message menu", titles.contains { $0.hasPrefix("Archive") && !$0.hasSuffix("(off)") } && titles.contains { $0.hasPrefix("Reply [") && $0.hasSuffix("(off)") }
                    && titles.contains { $0.hasPrefix("Mark All as Read") }, "\(titles)")
        session.clearSelection()
    }

    func markAllRead(_ fake: FakeBackend) async {
        await open(.inbox)
        let before = looks, unread = before.filter { !$0.isRead }.count
        guard unread > 0 else { return Debug.check("selection: unread mail", false) }
        await fake.resetCallCounts()
        session.markAllRead()
        let done = await Debug.wait(seconds: 5) { looks.allSatisfy(\.isRead) }
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-all-read")
        await sent()
        var left = -1
        if let inbox = await fake.mailboxID(for: .inbox) { left = await fake.headers(in: inbox).filter { !$0.isRead }.count }
        let calls = await fake.callCount(.apply)
        Debug.check("selection: Mark All as Read", done && !session.hasSelection, "\(session.actionToast?.text ?? "-"); on the server \(left) unread, \(calls) requests")
        press(6, "z", .command)
        let same = await Debug.wait(seconds: 5) { looks == before }
        await sent()
        Debug.check("selection: and back, each as it was", same)
    }

    /// More than the list has loaded, in one action.
    func everything(_ fake: FakeBackend) async {
        // A folded section is not on the screen, but in the mailbox.
        await open(.inbox)
        let folded = list.sections.last { $0.isCollapsed == false }?.kind
        if let folded { list.toggleCollapsed(folded) }
        defer { if let folded { list.toggleCollapsed(folded) } }
        await Debug.pause()
        press(0, "a", .command)
        _ = await Debug.wait(seconds: 3) { session.everything != nil }
        await Debug.pause()
        let rows = session.displayOrder.count, offer = session.selectAllOffer
        Debug.snapshotWindows(named: "selection-all")
        if offer != nil { session.selectEverything() }
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-everything")
        Debug.check("selection: ⌘A offers the rest only if there is more", (offer != nil) == (folded != nil) && count == max(offer ?? 0, rows), "rows \(rows), offered \(offer.map(String.init) ?? "nothing"), chosen \(count)")
        let chosen = count
        await fake.resetCallCounts()
        let clock = ContinuousClock(), start = clock.now
        press(14, "e")
        let blocked = start.duration(to: clock.now)
        let gone = await Debug.wait(seconds: 20) { list.rows.allSatisfy { !session.isPicked($0.id) } && !session.hasSelection && session.lastUndoTitle == "Archive" }
        await sent()
        let calls = await fake.callCount(.apply)
        Debug.check("selection: all of it at once", gone && blocked < .milliseconds(250) && calls <= 2, "\(chosen) conversations, main thread \(blocked), \(calls) requests, \(session.actionToast?.text ?? "-")")
        press(6, "z", .command)
        let back = await Debug.wait(seconds: 20) { session.displayOrder.count >= rows }
        await sent()
        Debug.check("selection: all of it back", back, "\(session.displayOrder.count)")
    }

    func deleting(_ fake: FakeBackend) async {
        await open(.trash)
        let rows = session.displayOrder.count
        guard rows >= 2 else { return Debug.check("selection: Trash has mail", false, "\(rows)") }
        choose(2)
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-trash")
        press(51, "\u{7F}")
        await Debug.pause()
        guard session.capabilities.deletesPermanently else {
            return Debug.check("selection: nothing is deleted for good where the server does not allow it", session.deletionQuestion == nil && count == 2)
        }
        guard let question = session.deletionQuestion, case let .messages(_, number) = question else { return Debug.check("selection: ⌫ in Trash asks", false) }
        session.confirmDeletion(question)
        let gone = await Debug.wait(seconds: 5) { session.displayOrder.count == rows - 2 }
        await sent()
        Debug.check("selection: ⌫ in Trash asks once about all", number == 2 && gone, session.actionToast?.text ?? "-")
    }

    // MARK: - Palette

    private var lines: [PaletteModel.Item] { model.palette.sections.flatMap(\.items) }

    private func openPalette() async {
        guard let event = Debug.key(40, "k", .command, in: window) else { return }
        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
        _ = await Debug.wait(seconds: 3) { model.palette.isOpen }
        await Debug.pause()
    }

    private func type(_ code: UInt16, _ characters: String) {
        if let event = Debug.key(code, characters, in: window) { window.sendEvent(event) }
    }

    private func best(_ text: String) -> String {
        model.palette.query = text
        return lines.first { $0.id == model.palette.highlightedID }?.title ?? "-"
    }

    func palette() async {
        UserDefaults(suiteName: nil)?.removeObject(forKey: "palette.recent")
        model.environment.settings.removeObject(forKey: "palette.recent")
        await open(.inbox)
        choose(2)
        await openPalette()
        Debug.snapshotWindows(named: "palette")
        await Debug.snapshotDark(named: "palette-dark")
        let sections = model.palette.sections.map(\.title)
        Debug.check("palette: ⌘K opens it, with everything that can be done now", model.palette.isOpen && sections.first == "Message" && lines.allSatisfy(\.isEnabled)
                    && lines.contains { $0.title == "Archive" } && !lines.contains { $0.title == "Reply" }, "\(sections), \(lines.count) lines")
        Debug.check("palette: the field has the keyboard", window.firstResponder is NSText)
        for character in "achive" { type(0, String(character)) }
        let typed = await Debug.wait(seconds: 3) { model.palette.query == "achive" }
        await Debug.pause()
        Debug.snapshotWindows(named: "palette-typo")
        Debug.check("palette: a typo still finds the command", typed && lines.first?.title == "Archive", "“\(model.palette.query)” \(lines.prefix(4).map(\.title))")
        type(36, "\r")
        let archived = await Debug.wait(seconds: 5) { session.actionToast?.text == "2 conversations archived" && !model.palette.isOpen }
        Debug.check("palette: Return runs it on the selection", archived, session.actionToast?.text ?? "-")
        session.undoLastAction()
        await sent()

        await openPalette()
        let recent = model.palette.sections.first { $0.title == "Recent" }
        // Nothing is chosen now, so the command does not apply and is not offered.
        Debug.check("palette: a recent command is offered only when it applies", recent == nil, recent?.items.map(\.title).joined(separator: ", ") ?? "none")
        let answers = [("receipts go", "Go to Receipts"), ("snet", "Go to Sent"), ("calender", "Calendar"), ("setting accounts", "Settings: Accounts"),
                       ("read all", "Mark All as Read"), ("dark", "Settings: General"), ("new mesage", "New Message"), ("address book", "Contacts")]
        let wrong = answers.compactMap { query, title in let found = best(query); return found == title ? nil : "\(query) → \(found)" }
        Debug.check("palette: words in any order, with mistakes", wrong.isEmpty, wrong.joined(separator: "; "))
        model.palette.query = "reply"
        await Debug.pause()
        Debug.snapshotWindows(named: "palette-disabled")
        Debug.check("palette: what does not apply is dimmed and does not run", lines.first { $0.title == "Reply" }?.isEnabled == false && lines.first { $0.id == model.palette.highlightedID }?.isEnabled != false)
        _ = best("someone@example.com")
        await Debug.pause()
        Debug.snapshotWindows(named: "palette-address")
        Debug.check("palette: an address offers to write and to search", lines.prefix(2).map(\.title) == ["New Message to someone@example.com", "Search Mail from someone@example.com"], "\(lines.prefix(3).map(\.title))")
        if let person = list.rows.first(where: { ($0.from.first?.name ?? "").contains(" ") })?.from.first {
            let name = person.displayName
            _ = best(name)
            await Debug.pause()
            Debug.snapshotWindows(named: "palette-person")
            let titles = lines.map(\.title)
            Debug.check("palette: a name offers the same", titles.contains("New Message to \(name)") && titles.contains("Search Mail from \(name)"), "\(titles.prefix(4))")
            if let item = lines.first(where: { $0.title == "Search Mail from \(name)" }) { model.palette.choose(item) }
            let found = await Debug.wait(seconds: 10) { session.search.isActive && !session.search.results.isEmpty }
            Debug.check("palette: and searches their mail", found && session.search.results.allSatisfy { $0.row.from.first?.email == person.email }, "\(session.search.results.count)")
        }
        await openPalette()
        _ = best("quarterly zzz plan")
        Debug.check("palette: anything else is searched for", lines.last?.title == "Search for “quarterly zzz plan”" && lines.contains { $0.id == model.palette.highlightedID })
        type(53, "\u{1B}")
        let closed = await Debug.wait(seconds: 3) { !model.palette.isOpen }
        Debug.check("palette: Esc closes only it", closed && session.search.isActive)
        session.search.clear()
        await openPalette()
        _ = best("go to calendar")
        model.palette.submit()
        let inCalendar = await Debug.wait(seconds: 3) { model.section == .calendar }
        await openPalette()
        Debug.snapshotWindows(named: "palette-calendar")
        let noMail = !lines.contains { $0.title == "Mark All as Read" }, isRecent = model.palette.sections.first?.title != "Recent" || !lines.contains { $0.title == "Calendar" }
        _ = best("go receipts")
        model.palette.submit()
        let home = await Debug.wait(seconds: 3) { model.section == .mail && session.selectedMailboxTitle == "Receipts" }
        Debug.check("palette: it works from the calendar too", inCalendar && noMail && isRecent && home, "\(inCalendar) \(noMail) \(isRecent) \(home)")
        await openPalette()
        Debug.check("palette: recent commands come first", model.palette.sections.first.map { $0.title == "Recent" && $0.items.first?.title == "Calendar" } == true,
                    "\(model.palette.sections.first?.items.map(\.title) ?? [])")
        Debug.snapshotWindows(named: "palette-recent")
        let first = model.palette.highlightedID
        type(125, "\u{F701}")
        await Debug.pause()
        let second = model.palette.highlightedID
        type(126, "\u{F700}")
        await Debug.pause()
        Debug.check("palette: ↓ and ↑ move the highlight", first != second && model.palette.highlightedID == first)
        model.palette.close()
        let ids = CommandRegistry.all.map(\.id) + (CommandContext(model).map { context in CommandRegistry.providers.flatMap { $0(context) } } ?? []).map(\.id)
        Debug.check("palette: every command has an id of its own", Set(ids).count == ids.count, "\(ids.count) commands")
    }

    func shortcuts() async {
        await openPalette()
        _ = best("settings shortcuts")
        model.palette.submit()
        let opened = await Debug.wait(seconds: 5) { Debug.settingsWindow != nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-shortcuts")
        Debug.check("palette: opens a page of the settings", opened && model.settingsPane == .shortcuts)
        Debug.settingsWindow?.close()
    }

    // MARK: - Several mailboxes

    func accounts() async {
        _ = await Debug.wait(seconds: 10) { model.sessions.count > 1 }
        guard let other = model.sessions.first(where: { $0 !== session }) else { return Debug.check("selection: a second mailbox", false) }
        choose(2)
        let chosen = count
        await openPalette()
        _ = best("switch \(other.name.text)")
        await Debug.pause()
        Debug.snapshotWindows(named: "palette-accounts")
        model.palette.submit()
        let switched = await Debug.wait(seconds: 5) { model.session === other }
        await Debug.pause()
        Debug.snapshotWindows(named: "selection-other-account")
        Debug.check("palette: switches the mailbox", switched)
        model.show(session)
        await Debug.pause()
        Debug.check("selection: another account ends it", chosen == 2 && !session.hasSelection && !other.hasSelection)
        let ids = (CommandContext(model).map { context in CommandRegistry.providers.flatMap { $0(context) } } ?? []).map(\.id)
        Debug.check("palette: ids are unique with several mailboxes", Set(ids).count == ids.count)
    }
}
#endif
