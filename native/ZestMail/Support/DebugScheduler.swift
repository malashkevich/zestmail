#if DEBUG
import AppKit
import SwiftUI
import ZestCore
import ZestDesktop
import ZestEngine
import ZestStore

// `-debug-scheduler`: folders and labels, snoozing, sending later, reminders without a reply. Meant for the demo: with
// `-fake` labels, with `-fake-folders` folders. Real time: the moments are a few seconds away.
extension DebugSupport {
    static func schedulerScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session,
              let fake = model.environment.fakeConnector?.backend else { return check("scheduler: demo", false) }
        model.section = .mail
        NSApp.appearance = NSAppearance(named: .aqua)
        let loaded = await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil }
        check("scheduler: the demo is loaded", loaded)
        let scene = SchedulerScene(model: model, session: session, fake: fake)
        await scene.mailboxes()
        await scene.snoozing()
        await scene.returning()
        await scene.reply()
        await scene.sendingLater()
        await scene.late()
        await scene.reminding()
        await scene.settings()
        NSApp.appearance = nil
        log("DONE")
    }
}

@MainActor
private struct SchedulerScene {
    typealias Debug = DebugSupport
    let model: AppModel
    let session: MailSession
    let fake: FakeBackend

    private var list: MessageListModel { session.messageList }
    private var conversations: [MessageRow] { list.sections.flatMap(\.rows) }
    private var word: String { session.mailboxWord }
    private func node(_ title: String, in nodes: [MailboxNode]? = nil) -> MailboxNode? {
        for node in nodes ?? session.sidebar.userNodes {
            if node.title == title { return node }
            if let found = self.node(title, in: node.children ?? []) { return found }
        }
        return nil
    }
    private func isListed(_ subject: String) -> Bool { conversations.contains { $0.subject == subject } }
    private func victim() -> MessageRow? {
        conversations.first { row in row.threadMessageCount == 1 && !row.subject.isEmpty && list.rows.filter { $0.subject == row.subject }.count == 1 }
    }
    private func isOnServer(_ subject: String, _ role: MailboxRole) async -> Bool {
        guard let mailbox = await fake.mailboxID(for: role) else { return false }
        return await fake.headers(in: mailbox).contains { $0.subject == subject }
    }
    private func settled() async { _ = await Debug.wait(seconds: 10) { session.pendingActionCount == 0 } }
    private func inbox() async {
        session.openInbox()
        session.selectedMessageID = nil
        _ = await Debug.wait(seconds: 10) { list.isInbox && list.state == .loaded }
        await Debug.pause()
    }
    private func select(_ row: MessageRow) async {
        session.selectedMessageID = row.id
        _ = await Debug.wait(seconds: 10) { session.reader.header?.id == row.id }
        await Debug.pause()
    }
    private func press(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
        guard let window = Debug.mainWindow, let event = Debug.key(code, characters, modifiers, in: window) else { return }
        window.makeFirstResponder(nil)
        if !session.handleKey(event, in: window) { Debug.log("key \(characters) was not handled") }
    }
    /// The popover on the screen: the keys go to its field.
    private var popover: NSWindow? { NSApp.windows.first { $0.isVisible && !$0.isMailWindow && $0.firstResponder is NSText && !($0 is ComposeWindow) } }
    private func type(_ text: String) {
        for character in text {
            if let popover, let event = Debug.key(0, String(character), in: popover) { popover.sendEvent(event) }
        }
    }
    private func pressReturn() { if let popover, let event = Debug.key(36, "\r", in: popover) { popover.sendEvent(event) } }
    private var posted: [MailNotification] { (model.environment.notifications as? FakeNotificationCenter)?.posted ?? [] }

    // MARK: - Steps

    func mailboxes() async {
        await inbox()
        Debug.snapshotWindows(named: "sched-sidebar")
        session.askForNewMailbox()
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-new-mailbox")
        session.mailboxQuestion = nil
        await Debug.pause()
        session.createMailbox(named: "Trips")
        let isMade = await Debug.wait(seconds: 5) { node("Trips") != nil }
        if let trips = node("Trips") { session.createMailbox(named: "Kyoto", in: trips.id) }
        let isNested = await Debug.wait(seconds: 5) { node("Trips")?.children?.contains { $0.title == "Kyoto" } == true }
        let onServer = await fake.mailboxID(forPath: "Trips/Kyoto") != nil
        Debug.check("scheduler: a new \(word), and one inside it", isMade && isNested && onServer)

        guard let row = victim() else { return Debug.check("scheduler: a message", false) }
        await select(row)
        press(9, "v")
        _ = await Debug.wait(seconds: 3) { session.picker != nil && popover != nil }
        type("Taxes")
        _ = await Debug.wait(seconds: 3) { session.picker?.newName == "Taxes" }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-picker-create")
        let isOffered = session.picker?.newName == "Taxes"
        pressReturn()
        let moved = await Debug.wait(seconds: 5) { node("Taxes") != nil && !isListed(row.subject) }
        await settled()
        var isThere = false
        if let taxes = await fake.mailboxID(forPath: "Taxes") { isThere = await fake.headers(in: taxes).contains { $0.subject == row.subject } }
        Debug.check("scheduler: Move offers to create, and moves there", isOffered && moved && isThere, session.actionToast?.text ?? "-")

        guard let taxes = node("Taxes") else { return }
        session.selectedMailboxID = taxes.id
        await Debug.pause()
        session.renameMailbox(taxes.id, to: "Taxes 2026")
        let isRenamed = await Debug.wait(seconds: 5) { session.sidebar.node(for: taxes.id)?.title == "Taxes 2026" }
        _ = await Debug.wait(seconds: 5) { list.rows.contains { $0.subject == row.subject } }
        let isStillThere = isListed(row.subject)
        Debug.check("scheduler: rename keeps the messages and the selection", isRenamed && isStillThere && session.selectedMailboxID == taxes.id)
        if let renamed = session.sidebar.node(for: taxes.id) { session.askToDelete(renamed) }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-delete-mailbox")
        session.mailboxQuestion = nil
        await Debug.pause()
        session.deleteMailbox(taxes.id)
        let isGone = await Debug.wait(seconds: 5) { session.sidebar.node(for: taxes.id) == nil && session.selectedMailboxRole == .inbox }
        var keeps = false
        if let all = await fake.mailboxID(for: .all) { keeps = await fake.headers(in: all).contains { $0.subject == row.subject } }
        Debug.check("scheduler: delete opens Inbox; the mail is \(keeps ? "kept" : "gone")", isGone && keeps == session.capabilities.keepsMailOfDeletedMailbox)
        if let trips = node("Trips") { session.deleteMailbox(trips.id) }
        let isTreeGone = await Debug.wait(seconds: 5) { node("Trips") == nil && node("Kyoto") == nil }
        Debug.check("scheduler: delete takes what is inside", isTreeGone)
    }

    func snoozing() async {
        await inbox()
        guard let row = victim() else { return Debug.check("scheduler: snooze", false) }
        await select(row)
        press(4, "h")
        _ = await Debug.wait(seconds: 3) { session.laterRequest != nil && popover != nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-snooze")
        await Debug.snapshotDark(named: "sched-snooze-dark")
        type("tomorrow 9am")
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-snooze-typed")
        pressReturn()
        let gone = await Debug.wait(seconds: 5) { !isListed(row.subject) && session.actionToast?.canUndo == true }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-snoozed-toast")
        await settled()
        let due = session.schedule.items.first?.due, expected = Calendar.current.date(byAdding: .day, value: 1, to: Date())
            .flatMap { Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: $0) }
        let isInInbox = await isOnServer(row.subject, .inbox)
        Debug.check("scheduler: H, a typed time, Return: snoozed", gone && !isInInbox && due == expected, session.actionToast?.text ?? "-")
        guard let snoozed = session.sidebar.snoozedID else { return Debug.check("scheduler: the Snoozed entry", false) }
        Debug.check("scheduler: the app's own \(word) is not among the user's", node("ZestMail") == nil && node("Snoozed") == nil
                    && !session.pickerItems(.move).contains { $0.path.contains("Snoozed") } && !session.canDrop(on: snoozed))
        session.selectedMailboxID = snoozed
        _ = await Debug.wait(seconds: 5) { isListed(row.subject) }
        if let listed = conversations.first(where: { $0.subject == row.subject }) {
            await select(listed)
            press(4, "h")
            await Debug.pause()
        }
        Debug.snapshotWindows(named: "sched-snoozed-list")
        Debug.check("scheduler: Snoozed says until when, H offers to return", session.schedule.note(for: row, isInbox: false)?.hasPrefix("Until ") == true
                    && session.laterRequest?.isSnoozed == true, session.schedule.note(for: row, isInbox: false) ?? "-")
        session.laterRequest = nil
        session.undoLastAction()
        let undone = await Debug.wait(seconds: 5) { session.schedule.items.isEmpty }
        await inbox()
        await settled()
        let isBack = await isOnServer(row.subject, .inbox)
        Debug.check("scheduler: ⌘Z takes the snooze back", undone && isListed(row.subject) && isBack)

        if let row = victim() {
            session.snooze([row.id], until: Date().addingTimeInterval(3600))
            _ = await Debug.wait(seconds: 5) { !isListed(row.subject) && !session.schedule.items.isEmpty }
            session.unsnooze([row.id])
            let isBack = await Debug.wait(seconds: 5) { isListed(row.subject) && session.schedule.items.isEmpty }
            Debug.check("scheduler: unsnoozed by hand", isBack)
        }
    }

    func returning() async {
        await inbox()
        // One that is far from the top, so that its place says something.
        guard let row = conversations.last(where: { $0.threadMessageCount == 1 && $0.isRead }) else { return Debug.check("scheduler: return", false) }
        session.snooze([row.id], until: Date().addingTimeInterval(3))
        func isHere() -> Bool { conversations.contains { $0.id == row.id } }
        let gone = await Debug.wait(seconds: 2.5) { !isHere() }
        let isBack = await Debug.wait(seconds: 10) { conversations.first?.id == row.id }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-returned")
        let note = session.schedule.note(for: row, isInbox: true)
        let notification = posted.last { $0.target == .returned(session.accountID, row.id) }
        Debug.check("scheduler: comes back on time, at the top, marked", gone && isBack && note == "Back from snooze", "gone=\(gone) back=\(isBack) \(note ?? "-")")
        Debug.check("scheduler: with a notification", notification?.subtitle == "Back from snooze", notification?.title ?? "-")
        await select(row)
        let isSeen = await Debug.wait(seconds: 5) { session.schedule.returned.first?.item.isSeen == true }
        Debug.check("scheduler: opened, it is no longer news", isSeen)
        press(14, "e")
        let isDone = await Debug.wait(seconds: 5) { session.schedule.returned.isEmpty && !isHere() }
        Debug.check("scheduler: archived, it is forgotten", isDone)
        await settled()
    }

    func reply() async {
        await inbox()
        let subject = "Debug quote", sender = EmailAddress(name: "Debug Sender", email: "sender@example.com")
        _ = try? await fake.deliver(from: sender, subject: subject)
        _ = await Debug.wait(seconds: 10) { isListed(subject) }
        guard let row = conversations.first(where: { $0.subject == subject }) else { return Debug.check("scheduler: reply", false) }
        session.snooze([row.id], until: Date().addingTimeInterval(86400))
        _ = await Debug.wait(seconds: 5) { !isListed(subject) }
        await settled()
        if let id = await fake.headersByMailbox().values.joined().first(where: { $0.subject == subject })?.id {
            _ = try? await fake.deliver(from: sender, subject: "Re: " + subject, replyingTo: id)
        }
        let isBack = await Debug.wait(seconds: 10) { conversations.contains { $0.subject == "Re: " + subject && $0.threadMessageCount == 2 } && session.schedule.returned.count == 1 }
        await Debug.pause()
        Debug.check("scheduler: a reply wakes the conversation early", isBack && session.schedule.returned.first?.item.reason == .reply)
        await settled()
    }

    private func write(_ subject: String) async -> ComposeWindowController? {
        session.compose(to: EmailAddress(name: "Debug Friend", email: "friend@example.com"))
        _ = await Debug.wait(seconds: 10) { session.composers.debugControllers.first?.model.editor.isReady == true }
        let controller = session.composers.debugControllers.first
        controller?.model.subject = subject
        await Debug.pause()
        return controller
    }

    /// The toolbar is the fullest in a reply: two ways to send, their arrow and the bell.
    private func narrowReply() async {
        guard let row = victim() else { return }
        await select(row)
        session.reply(.reply)
        _ = await Debug.wait(seconds: 10) { session.composers.debugControllers.first?.model.editor.isReady == true }
        guard let controller = session.composers.debugControllers.first else { return }
        controller.window.setContentSize(controller.window.minSize)
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-reply-narrow")
        let width = controller.window.frame.width
        Debug.check("scheduler: a reply fits the narrowest window", width <= controller.window.minSize.width, "\(width)")
        controller.closeNow()
        _ = await Debug.wait(seconds: 5) { session.composers.isEmpty }
    }

    func sendingLater() async {
        await inbox()
        await narrowReply()
        guard let controller = await write("Debug later") else { return Debug.check("scheduler: compose", false) }
        controller.model.reminder = .days(3)
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-compose")
        let frame = controller.window.frame
        controller.window.setContentSize(controller.window.minSize)
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-compose-narrow")
        controller.window.setFrame(frame, display: true)
        await popoverSnapshots(controller)
        let date = LaterTimes(session.preferences).sendChoices()[1].date
        controller.send(at: date)
        let isWaiting = await Debug.wait(seconds: 5) { session.schedule.sends.count == 1 && session.composers.isEmpty }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-scheduled-toast")
        let isDraft = await Debug.waitFor(seconds: 10) { await isOnServer("Debug later", .drafts) }
        try? await session.engine.flushDrafts()
        let isSentEarly = await isOnServer("Debug later", .sent)
        Debug.check("scheduler: a scheduled message waits as a draft; quitting does not send it", isWaiting && isDraft && !isSentEarly, session.actionToast?.text ?? "-")
        session.show(.scheduled)
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-scheduled-list")
        guard let draft = session.schedule.sends.first?.draft else { return }
        session.openLocalDraft(draft)
        let isEditing = await Debug.wait(seconds: 10) { session.composers.debugControllers.first?.model.editor.isReady == true && session.schedule.sends.isEmpty }
        let model = session.composers.debugControllers.first?.model
        Debug.check("scheduler: Edit returns it to a draft, with its reminder", isEditing && model?.reminder == .days(3) && session.notice != nil, session.notice ?? "-")
        session.composers.debugControllers.first?.send(at: Date().addingTimeInterval(3600))
        _ = await Debug.wait(seconds: 5) { session.schedule.sends.count == 1 }
        session.reschedule(draft, at: Date().addingTimeInterval(3))
        let isGone = await Debug.waitFor(seconds: 15) { await isOnServer("Debug later", .sent) }
        let isDraftGone = await Debug.waitFor(seconds: 10) { await !isOnServer("Debug later", .drafts) }
        _ = await Debug.wait(seconds: 5) { session.schedule.sends.isEmpty && !session.schedule.reminders.isEmpty }
        Debug.check("scheduler: rescheduled, it goes out on time and the reminder starts", isGone && isDraftGone && session.schedule.sends.isEmpty
                    && session.schedule.reminders.count == 1)
        session.show(.reminders)
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-reminders-list")
        if let item = session.schedule.reminders.first { session.cancelReminder(item) }
        let isCancelled = await Debug.wait(seconds: 5) { session.schedule.reminders.isEmpty }
        Debug.check("scheduler: a reminder can be cancelled", isCancelled)
    }

    /// The popovers of the compose window, opened with the mouse: where the buttons are is known from the design.
    private func popoverSnapshots(_ controller: ComposeWindowController) async {
        controller.show()
        await Debug.pause()
        for (name, x) in [("sched-send-later", 112), ("sched-compose-reminder", 144)] as [(String, CGFloat)] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 25), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: controller.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                     pressure: type == .leftMouseUp ? 0 : 1) else { continue }
                controller.window.sendEvent(event)
            }
            await Debug.pause()
            Debug.snapshotWindows(named: name)
            if let popover, let event = Debug.key(53, "\u{1B}", in: popover) { popover.sendEvent(event) }
            await Debug.pause()
        }
    }

    func late() async {
        await inbox()
        guard let controller = await write("Debug late") else { return }
        // As if the Mac had slept through it.
        await session.engine.setLateSendLimit(-1)
        controller.send(at: Date().addingTimeInterval(2))
        let isAsking = await Debug.wait(seconds: 15) { !session.schedule.lateSends.isEmpty }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-late")
        let isSent = await isOnServer("Debug late", .sent)
        Debug.check("scheduler: too late, it asks instead of sending", isAsking && !isSent && posted.contains { $0.target == .unsent(session.accountID) })
        await session.engine.setLateSendLimit(3600)
        if let draft = session.schedule.lateSends.first?.draft { session.sendNow(draft) }
        let isGone = await Debug.waitFor(seconds: 30) { await isOnServer("Debug late", .sent) }
        Debug.check("scheduler: Send Now sends it", isGone && session.schedule.sends.isEmpty)
    }

    func reminding() async {
        await inbox()
        guard let controller = await write("Debug question") else { return }
        controller.model.reminder = .date(Date().addingTimeInterval(16))
        session.preferences.value.undoSendDelay = 5
        controller.send()
        let isBack = await Debug.wait(seconds: 40) { conversations.first?.subject == "Debug question" }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-no-reply")
        guard let row = conversations.first(where: { $0.subject == "Debug question" }) else { return Debug.check("scheduler: no reply", false) }
        let note = session.schedule.note(for: row, isInbox: true)
        Debug.check("scheduler: without a reply it is at the top of Inbox", isBack && note == "No reply"
                    && posted.contains { $0.target == .returned(session.accountID, row.id) && $0.subtitle == "No reply yet" }, note ?? "-")
        await select(row)
        Debug.snapshotWindows(named: "sched-no-reply-open")
        press(4, "h")
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-remind-again")
        Debug.check("scheduler: H on the user's own message offers a reminder", session.laterRequest?.kind == .remind)
        session.laterRequest = nil
        press(14, "e")
        let isGone = await Debug.wait(seconds: 5) { !isListed("Debug question") }
        await settled()
        let isInSent = await isOnServer("Debug question", .sent)
        Debug.check("scheduler: E takes it out of Inbox and leaves it in Sent", isGone && isInSent)
    }

    func settings() async {
        guard let main = Debug.mainWindow, let comma = Debug.key(43, ",", .command, in: main) else { return }
        model.settingsPane = .composing
        _ = NSApp.mainMenu?.performKeyEquivalent(with: comma)
        _ = await Debug.wait(seconds: 5) { Debug.settingsWindow != nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-settings")
        session.preferences.value.morningHour = 10
        let morning = LaterTimes(session.preferences).snoozeChoices().first { $0.title == "Tomorrow Morning" }?.date
        Debug.check("scheduler: the morning is a setting", morning.map { Calendar.current.component(.hour, from: $0) } == 10)
        session.preferences.value.morningHour = LaterTimes.defaultMorningHour
        model.settingsPane = .shortcuts
        await Debug.pause()
        Debug.snapshotWindows(named: "sched-shortcuts")
        Debug.settingsWindow?.close()
    }
}
#endif
