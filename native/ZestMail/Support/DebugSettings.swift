#if DEBUG
import AppKit
import ZestCore
import ZestDesktop
import ZestEngine
import ZestStore

// `-debug-settings`: what the settings change in the app, then the settings window itself, every tab in both themes.
// Meant for the demo: with `-fake` one mailbox, with `-fake-accounts` two.
extension DebugSupport {
    static func settingsScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil && model.calendar != nil }), let session = model.session,
              let fake = model.environment.fakeConnector?.mailboxes.first?.backend else { return check("settings: demo", false) }
        model.section = .mail
        let loaded = await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil }
        check("settings: the demo is loaded", loaded)
        await settingsAppearance(model: model, session: session)
        await settingsNotifications(model: model, session: session, fake: fake)
        // Before the messages are archived: one of them is needed for a reply to everyone.
        await settingsComposing(model: model, session: session)
        await settingsReading(model: model, session: session, fake: fake)
        await settingsWindow(model: model, session: session, fake: fake)
        check("settings: they are saved", AppPreferences(from: model.environment.settings) == model.preferences.value
              && session.settings.string(.signature) == session.signature)
        log("DONE")
    }

    private static func settingsAppearance(model: AppModel, session: MailSession) async {
        let preferences = model.preferences
        func isDark() -> Bool { mainWindow?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
        session.selectedMessageID = session.messageList.rows.first { $0.isRead }?.id ?? session.messageList.rows.first?.id
        for (choice, dark) in [(AppPreferences.Appearance.dark, true), (.light, false)] {
            preferences.value.appearance = choice
            let applied = await wait(seconds: 3) { isDark() == dark && session.reader.darkMode == dark && session.conversation.darkMode == dark }
            await pause()
            snapshotWindows(named: "settings-appearance-\(choice.rawValue)")
            check("settings: \(choice.rawValue) appearance, in the message too", applied)
        }
        preferences.value.appearance = .system
        check("settings: the system's appearance", NSApp.appearance == nil)

        let badge = NSApp.dockTile.badgeLabel
        preferences.value.dockBadge = false
        let isOff = NSApp.dockTile.badgeLabel == nil
        preferences.value.dockBadge = true
        check("settings: the badge", badge != nil && isOff && NSApp.dockTile.badgeLabel == badge, badge ?? "-")
        session.selectedMessageID = nil
    }

    private static func settingsNotifications(model: AppModel, session: MailSession, fake: FakeBackend) async {
        guard let center = model.environment.notifications as? FakeNotificationCenter else { return check("settings: notifications", false) }
        let preferences = model.preferences
        let friend = EmailAddress(name: "Debug Friend", email: "friend@debug.example"), stranger = EmailAddress(email: "stranger@debug.example")
        func isPosted(_ subject: String) -> Bool { center.posted.contains { $0.subtitle == subject } }
        func deliver(_ subject: String, from sender: EmailAddress) async {
            _ = try? await fake.deliver(from: sender, subject: subject)
            _ = await wait(seconds: 20) { session.messageList.rows.contains { $0.subject == subject } }
        }
        preferences.value.mailNotifications = false
        await deliver("Debug silent", from: stranger)
        // The list may know the message before the notifier does: it asks the settings when its turn comes.
        try? await Task.sleep(for: .seconds(1))
        preferences.value.mailNotifications = true
        await deliver("Debug loud", from: stranger)
        let loud = await wait(seconds: 5) { isPosted("Debug loud") }
        check("settings: notifications can be turned off", loud && !isPosted("Debug silent"),
              "on=\(loud) off=\(isPosted("Debug silent"))")

        preferences.value.importantNotificationsOnly = true
        session.setVIP(friend, true)
        _ = await wait(seconds: 3) { session.isVIP(friend) }
        await deliver("Debug unimportant", from: stranger)
        await deliver("Debug important", from: friend)
        let important = await wait(seconds: 5) { isPosted("Debug important") }
        check("settings: only important mail", important && !isPosted("Debug unimportant"))
        preferences.value.importantNotificationsOnly = false
        session.setVIP(friend, false)
        _ = await wait(seconds: 3) { !session.isVIP(friend) }
    }

    private static func settingsReading(model: AppModel, session: MailSession, fake: FakeBackend) async {
        let preferences = model.preferences, list = session.messageList, images = session.remoteImages
        func areShown(_ shown: Bool) async -> Bool { await wait(seconds: 5) { session.reader.content?.remoteImagesAllowed == shown } }

        // Remote images: the trusted senders are shared with the open message.
        if let remote = list.rows.first(where: { $0.subject.contains("getaway") }), let sender = remote.from.first?.email.lowercased() {
            session.selectedMessageID = remote.id
            let asks = await areShown(false)
            session.reader.alwaysShowsImagesFromSender = true
            let trusted = await areShown(true) && images.senders == [sender]
            images.setTrusted(sender, false)
            let removed = await areShown(false)
            check("settings: a trusted sender can be removed", asks && trusted && removed && session.settings.strings(.remoteImageSenders).isEmpty
                  && !session.reader.alwaysShowsImagesFromSender, "asks=\(asks) trusted=\(trusted) removed=\(removed)")
            preferences.value.showsRemoteImages = true
            let all = await areShown(true)
            preferences.value.showsRemoteImages = false
            let none = await areShown(false)
            check("settings: images are always shown", all && none)
        } else {
            check("settings: a message with remote images", false)
        }
        session.selectedMessageID = nil
        await pause()

        // Junk still asks.
        if let junk = session.sidebar.roleNodes.first(where: { $0.role == .junk })?.id, let inbox = session.selectedMailboxID,
           let victim = list.rows.first(where: { $0.subject.contains("getaway") }) {
            preferences.value.showsRemoteImages = true
            session.move([victim.id], to: junk)
            _ = await wait(seconds: 5) { list.row(for: victim.id) == nil && session.pendingActionCount == 0 }
            session.selectedMailboxID = junk
            _ = await wait(seconds: 10) { list.rows.contains { $0.subject == victim.subject } }
            session.selectedMessageID = list.rows.first { $0.subject == victim.subject }?.id
            check("settings: images in Junk still ask", await areShown(false))
            preferences.value.showsRemoteImages = false
            session.selectedMailboxID = inbox
            _ = await wait(seconds: 10) { list.rows.count > 5 }
        } else {
            check("settings: Junk", false)
        }

        // Marking as read.
        func unread() -> MessageRow? { list.conversationRows.first { !$0.isRead && $0.threadMessageCount == 1 } }
        preferences.value.markAsRead = .manually
        if let row = unread() {
            session.selectedMessageID = row.id
            try? await Task.sleep(for: .milliseconds(1500))
            let stays = list.row(for: row.id)?.isRead == false
            preferences.value.markAsRead = .delayed
            session.selectedMessageID = nil
            session.selectedMessageID = row.id
            try? await Task.sleep(for: .milliseconds(1500))
            let waits = list.row(for: row.id)?.isRead == false
            let read = await wait(seconds: 5) { list.row(for: row.id)?.isRead == true }
            check("settings: marking as read, by hand and after a while", stays && waits && read, "stays=\(stays) waits=\(waits) read=\(read)")
        } else {
            check("settings: an unread message", false)
        }
        preferences.value.markAsRead = .opened

        // What is opened after archiving.
        for choice in AppPreferences.AfterRemoval.allCases {
            preferences.value.afterRemoval = choice
            let order = session.displayOrder
            guard order.count > 4 else { check("settings: after archiving", false); break }
            session.selectedMessageID = order[2]
            await pause()
            // Opening may have moved nothing: an open message stays in its section.
            let now = session.displayOrder, index = now.firstIndex(of: order[2]) ?? 2
            session.archiveSelected()
            let expected: MessageID? = switch choice {
            case .next: now[index + 1]
            case .previous: now[index - 1]
            case .nothing: nil
            }
            check("settings: after archiving, \(choice.rawValue)", session.selectedMessageID == expected)
            _ = await wait(seconds: 5) { list.row(for: order[2]) == nil }
        }
        preferences.value.afterRemoval = .next

        preferences.value.listDensity = .compact
        await pause()
        snapshotWindows(named: "settings-compact-light")
        await snapshotDark(named: "settings-compact-dark")
        NSApp.appearance = nil
        preferences.value.listDensity = .comfortable
        session.selectedMessageID = nil
    }

    private static func settingsComposing(model: AppModel, session: MailSession) async {
        let preferences = model.preferences
        func composer(_ matches: (ComposeModel) -> Bool) -> ComposeWindowController? { session.composers.debugControllers.first { matches($0.model) } }
        func text(_ controller: ComposeWindowController?) async -> String {
            guard let controller, await wait(seconds: 5, { controller.model.editor.isReady }) else { return "" }
            return (try? await controller.model.editor.webView.callAsyncJavaScript("return document.querySelector('.tiptap').innerText", contentWorld: .defaultClient)) as? String ?? ""
        }
        func close(_ controller: ComposeWindowController?) async {
            controller?.window.performClose(nil)
            _ = await wait(seconds: 5) { session.composers.isEmpty }
        }
        session.signature = "Debug Signature\nR&D <team>"

        // A new message that nobody wrote in leaves nothing behind.
        session.compose()
        _ = await wait(seconds: 5) { composer { $0.subject.isEmpty } != nil }
        let new = composer { $0.subject.isEmpty }
        let signed = await text(new)
        snapshotWindows(named: "settings-signature")
        let isUntouched = new?.model.hasContent == false
        await close(new)
        _ = await wait(seconds: 2) { session.localDrafts.isEmpty }
        check("settings: the signature is in a new message", signed.contains("Debug Signature") && signed.contains("R&D <team>") && isUntouched
              && session.localDrafts.isEmpty, "drafts=\(session.localDrafts.count) \(signed.debugDescription)")

        // A reply: the signature goes above the quote, which the editor keeps apart. The key follows the settings.
        guard let window = mainWindow, let keyR = key(15, "r", in: window), let keyA = key(0, "a", in: window),
              let several = session.messageList.rows.first(where: { $0.subject == "Q4 report and notes" }) else {
            return check("settings: a message to several people", false)
        }
        session.selectedMessageID = several.id
        _ = await wait(seconds: 10) { session.reader.content != nil }
        window.makeFirstResponder(nil)
        var copies: [String: Int] = [:], bodies: [String] = []
        for (name, choice, event) in [("R", AppPreferences.Reply.sender, keyR), ("R all", .everyone, keyR), ("A one", .everyone, keyA)] {
            preferences.value.replyKey = choice
            preferences.value.signsReplies = name != "A one"
            _ = session.handleKey(event, in: window)
            _ = await wait(seconds: 5) { !session.composers.isEmpty }
            let reply = composer { _ in true }
            bodies.append(await text(reply))
            copies[name] = (reply?.model.to.count ?? 0) + (reply?.model.cc.count ?? 0)
            await reply?.model.discard()
            _ = await wait(seconds: 5) { session.composers.isEmpty }
        }
        preferences.value.replyKey = .sender
        preferences.value.signsReplies = true
        check("settings: the signature is in a reply, unless turned off", bodies.count == 3 && bodies[0].contains("Debug Signature")
              && bodies[1].contains("Debug Signature") && !bodies[2].contains("Debug Signature"))
        check("settings: what R and A do", copies["R"] == copies["A one"] && copies["R all", default: 0] > copies["R", default: 0], "\(copies)")
        session.selectedMessageID = nil

        // The time to take a message back.
        for delay in [30, 5] {
            preferences.value.undoSendDelay = delay
            session.compose()
            _ = await wait(seconds: 5) { composer { $0.subject.isEmpty }?.model.editor.isReady == true }
            let message = composer { $0.subject.isEmpty }
            message?.model.to = [EmailAddress(email: "ann@example.com")]
            message?.model.subject = "Debug delay \(delay)"
            message?.send()
            _ = await wait(seconds: 5) { if case .queued = session.toast { session.composers.isEmpty } else { false } }
            let draft = session.localDrafts.first { $0.content.subject == "Debug delay \(delay)" }
            var left = 0.0
            if case let .queued(at)? = draft?.state { left = at.timeIntervalSinceNow }
            check("settings: undo send, \(delay) s", left > Double(delay) - 3 && left <= Double(delay), "\(left)")
            if let draft { session.undoSend(draft.id) }
            _ = await wait(seconds: 5) { !session.composers.isEmpty }
            await composer { _ in true }?.model.discard()
            _ = await wait(seconds: 5) { session.composers.isEmpty }
        }
        preferences.value.undoSendDelay = AppPreferences.defaultUndoSendDelay
    }

    /// The real window, opened with its key.
    private static func settingsWindow(model: AppModel, session: MailSession, fake: FakeBackend) async {
        // Something to show in every list.
        for sender in ["news@harbor.example", "hello@studio-north.example"] { session.remoteImages.setTrusted(sender, true) }
        session.signature = "Alex Morgan\nProduct, Northwind\n+1 555 010 0199"
        guard let main = mainWindow, let comma = key(43, ",", .command, in: main) else { return check("settings: open", false) }
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        _ = NSApp.mainMenu?.performKeyEquivalent(with: comma)
        func found() -> NSWindow? { NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) && $0.toolbar != nil } }
        guard await wait(seconds: 5, { found() != nil }), let settings = found() else { return check("settings: open", false) }
        await pause()
        let items = settings.toolbar?.items ?? []
        let tabs = ["General", "Accounts", "Reading", "Composing", "Smart Inbox", "Calendar", "Shortcuts"]
        check("settings: the tabs", items.map(\.label).filter { !$0.isEmpty } == tabs && settings.toolbar?.visibleItems?.count == items.count,
              "\(items.map(\.label)), \(settings.toolbar?.visibleItems?.count ?? 0) visible")
        func open(_ tab: String) async -> Bool {
            if let item = items.first(where: { $0.label == tab }), let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
            return await wait(seconds: 3) { settings.title == tab }
        }

        // A VIP typed in the window.
        let sender = EmailAddress(name: "Debug Newcomer", email: "newcomer@debug.example"), list = session.messageList
        _ = try? await fake.deliver(from: sender, subject: "Debug newcomer")
        _ = await wait(seconds: 20) { list.rows.contains { $0.subject == "Debug newcomer" } }
        func section() -> ListSection.Kind? { list.sections.first { $0.rows.contains { $0.subject == "Debug newcomer" } }?.kind }
        let wasNew = section() == .new
        _ = await open("Smart Inbox")
        await pause()
        settings.makeKeyAndOrderFront(nil)
        if let field = views(NSTextField.self, in: settings.contentView).first(where: \.isEditable) {
            settings.makeFirstResponder(field)
            (field.currentEditor() as? NSTextView)?.insertText("Newcomer@Debug.example", replacementRange: NSRange(location: 0, length: 0))
            await pause()
            (field.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }
        let isImportant = await wait(seconds: 5) { section() == .important }
        check("settings: a VIP added in the window is important", wasNew && isImportant && session.isVIP(sender), "\(list.inbox.vips)")

        for tab in tabs {
            let isShown = await open(tab)
            await pause()
            let name = tab.lowercased().replacingOccurrences(of: " ", with: "-"), size = settings.frame.size
            check("settings: the tab \(tab)", isShown && size.height <= (settings.screen?.visibleFrame.height ?? 0), "\(Int(size.width))×\(Int(size.height))")
            NSApp.appearance = NSAppearance(named: .aqua)
            await pause()
            snapshotWindows(named: "settings-\(name)-light")
            await snapshotDark(named: "settings-\(name)-dark")
        }
        NSApp.appearance = nil

        session.setVIP(sender, false)
        check("settings: a VIP that is removed is not important", await wait(seconds: 5) { section() != .important })
        session.setInboxMode(.newest)
        let newest = await wait(seconds: 3) { !list.isSmart }
        session.setInboxMode(.smart)
        check("settings: Inbox sections", newest)
        settings.close()
        main.makeKeyAndOrderFront(nil)
    }
}

private extension MessageListModel {
    /// The rows of the sections: one per conversation.
    var conversationRows: [MessageRow] { sections.flatMap(\.rows) }
}
#endif
