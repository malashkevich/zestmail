#if DEBUG
import AppKit
import SwiftUI
import ZestCore
import ZestDesktop
import ZestEngine
import ZestSearch
import ZestStore

// `-debug-splits`: the tabs of Inbox in the real window. What goes where, the keys, actions on one tab, new mail, the editor,
// the commands and the settings. Meant for the demo: `-fake` (labels), `-fake-folders` (folders), and with `-fake-accounts`
// the part about several mailboxes.
extension DebugSupport {
    static func splitsScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session,
              let fake = model.environment.fakeConnector?.mailboxes.first?.backend, let center = model.environment.notifications as? FakeNotificationCenter else {
            return check("splits: demo", false)
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        model.section = .mail
        check("splits: the demo is loaded", await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil })
        let scene = SplitsScene(model: model, session: session, fake: fake, center: center)
        if ProcessInfo.processInfo.arguments.contains("-fake-accounts") {
            await scene.accounts()
        } else {
            await scene.none()
            await scene.editor()
            await scene.dividing()
            await scene.keys()
            await scene.arriving()
            await scene.unread()
            await scene.actions()
            await scene.returning()
            await scene.searching()
            await scene.commands()
            await scene.changes()
            await scene.look()
            await scene.settings()
        }
        NSApp.appearance = nil
        log("DONE")
    }
}

@MainActor
private struct SplitsScene {
    typealias Debug = DebugSupport
    let model: AppModel
    let session: MailSession
    let fake: FakeBackend
    let center: FakeNotificationCenter

    private let digest = EmailAddress(name: "Weekly Digest", email: "digest@lists.example")
    private let robot = EmailAddress(name: "Build Robot", email: "noreply@builds.example")
    private let writer = EmailAddress(name: "Nina Newcomer", email: "nina@newcomer.example")

    private var splits: SplitsModel { session.splits }
    private var list: MessageListModel { session.messageList }
    private var ids: Set<MessageID> { Set(list.rows.map(\.id)) }
    private func isListed(_ subject: String) -> Bool { list.rows.contains { $0.subject == subject } }
    private func isPosted(_ subject: String) -> Bool { center.posted.contains { $0.subtitle == subject } }
    private func split(_ name: String) -> InboxSplit? { splits.splits.first { $0.name == name } }
    private func row(_ subject: String) -> MessageRow? { list.rows.first { $0.subject == subject } }

    private func deliver(_ subject: String, from sender: EmailAddress, headerLines: [String] = [], text: String = "Hello.") async {
        do {
            _ = try await fake.deliver(from: sender, subject: subject, text: text, date: Date(), replyingTo: nil, recipients: nil, headerLines: headerLines)
        } catch { Debug.check("deliver \(subject)", false, "\(error)") }
    }

    private func press(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
        guard let window = Debug.mainWindow, let event = Debug.key(code, characters, modifiers, in: window) else { return }
        window.makeFirstResponder(nil)
        if !session.handleKey(event, in: window) { Debug.log("key \(code) was not handled") }
    }

    private func settled() async { _ = await Debug.wait(seconds: 20) { session.pendingActionCount == 0 } }

    private func inbox() async {
        session.search.clear()
        session.openInbox()
        _ = await Debug.wait(seconds: 10) { list.isInbox && list.state == .loaded }
    }

    private func show(_ name: String?) async {
        session.openSplit(name.flatMap { split($0)?.id })
        _ = await Debug.wait(seconds: 5) { splits.tab(splits.selected) != nil }
        await Debug.pause()
    }

    /// Every message of Inbox is in one tab.
    private func isPartition(_ all: Set<MessageID>) -> Bool {
        guard let tabs = splits.tabs else { return false }
        let parts = [tabs.main] + splits.splits.compactMap { tabs.splits[$0.id] }
        return parts.reduce(0) { $0 + $1.messages.count } == all.count && Set(parts.flatMap(\.messages)) == all
    }

    // MARK: - Steps

    func none() async {
        await inbox()
        press(48, "\t")
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-none")
        Debug.check("splits: there are none at first, and no strip", splits.splits.isEmpty && !session.isShowingSplits && session.shownTab == nil)
    }

    func editor() async {
        await deliver("Debug digest 1", from: digest, headerLines: ["List-Id: <weekly.lists.example>", "List-Unsubscribe: <https://lists.example/off>"])
        await deliver("Debug digest 2", from: digest, headerLines: ["List-Id: <weekly.lists.example>", "List-Unsubscribe: <https://lists.example/off>"])
        await deliver("Debug build", from: robot)
        _ = await Debug.wait(seconds: 20) { isListed("Debug digest 2") && isListed("Debug build") }

        let model = SplitEditorModel(session: session, split: InboxSplit(name: "", query: ""))
        let isEmpty = model.isIncomplete && !model.canSave
        let suggestions = SplitSuggestion.all(domain: "example.com")
        var counts: [String] = []
        for suggestion in suggestions {
            model.choose(suggestion)
            _ = await Debug.wait(seconds: 5) { model.count != nil }
            counts.append("\(suggestion.title)=\(model.count ?? -1)")
            if !model.canSave || model.split.name != suggestion.title || model.filters.contains(where: { $0.problem != nil }) { counts.append("BAD") }
        }
        Debug.check("splits: the suggestions are queries that work", isEmpty && !counts.contains("BAD") && counts.contains("Newsletters=4") && (model.count ?? 0) > 0, counts.joined(separator: " "))
        model.query = "is:unr"
        let offers = model.completions.map(\.text)
        _ = model.complete()
        Debug.check("splits: the editor completes operators", offers.contains { $0.contains("is:unread") } && model.query.contains("is:unread"), "\(offers)")
        model.cancel()

        session.newSplit()
        _ = await Debug.wait(seconds: 5) { Debug.mainWindow?.attachedSheet != nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-editor-new")
        splits.editing = nil
        _ = await Debug.wait(seconds: 3) { Debug.mainWindow?.attachedSheet == nil }
        await Debug.pause()
        session.newSplit(query: "is:newsletter newer_than:30d")
        _ = await Debug.wait(seconds: 5) { Debug.mainWindow?.attachedSheet != nil }
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-editor")
        await Debug.snapshotDark(named: "splits-editor-dark")
        // The name has the cursor: typed and confirmed with Return.
        if let sheet = Debug.mainWindow?.attachedSheet {
            (sheet.firstResponder as? NSTextView)?.insertText("Newsletters", replacementRange: NSRange(location: 0, length: 0))
            await Debug.pause()
            if let event = Debug.key(36, "\r", in: sheet) { _ = sheet.performKeyEquivalent(with: event) }
        }
        let isMade = await Debug.wait(seconds: 5) { split("Newsletters") != nil && Debug.mainWindow?.attachedSheet == nil }
        Debug.check("splits: made in the editor, it opens", isMade && splits.selected == split("Newsletters")?.id)
        splits.editing = nil
    }

    func dividing() async {
        if split("Newsletters") == nil { await session.saveSplit(InboxSplit(name: "Newsletters", query: "is:newsletter"), opens: true) }
        if var news = split("Newsletters") {
            news.icon = "newspaper"; news.color = 0; news.query = "is:newsletter"
            await session.saveSplit(news, opens: false)
        }
        // It finds the newsletters too, but they are taken already.
        await session.saveSplit(InboxSplit(name: "Robots", query: "from:noreply,digest", icon: "bell", color: 5), opens: false)
        await splits.update()
        guard let mailbox = list.mailboxID, let all = try? await session.store.messages(in: mailbox, limit: 10_000).fetch() else { return Debug.check("splits: Inbox", false) }
        Debug.check("splits: they divide Inbox, nothing is twice or lost", isPartition(Set(all.map(\.id))),
                    "\(all.count) = \(splits.order.map { "\(splits.title(of: $0)):\(splits.tab($0)?.messages.count ?? -1)" })")
        await show("Newsletters")
        let news = isListed("Debug digest 1") && isListed("Debug digest 2") && !isListed("Debug build")
        await show("Robots")
        let robots = isListed("Debug build") && !isListed("Debug digest 1")
        await show(nil)
        let main = !isListed("Debug build") && !isListed("Debug digest 1") && list.rows.count > 5
        Debug.snapshotWindows(named: "splits-main")
        await Debug.snapshotDark(named: "splits-main-dark")
        Debug.check("splits: the first that matches has the message", news && robots && main, "\(news) \(robots) \(main)")
        Debug.check("splits: the sections stay inside a tab", list.isSmart && list.sections.count > 1, "\(list.sections.map(\.kind))")
        await splits.update()
        let unread = Set(((try? await session.store.messages(in: mailbox, limit: 10_000).fetch()) ?? []).filter { !$0.isRead }.map(\.id))
        let counted = splits.order.flatMap { splits.tab($0)?.unread ?? [] }
        Debug.check("splits: the unread counts add up", counted.count == unread.count && Set(counted) == unread, "\(counted.count) of \(unread.count)")
        if let time = splits.debugTime { Debug.log("time of the division: \(time)") }
    }

    func keys() async {
        await show(nil)
        press(48, "\t")
        let first = splits.selected == split("Newsletters")?.id
        press(48, "\t", .control)
        let second = splits.selected == split("Robots")?.id
        press(48, "\t")
        let around = splits.selected == nil
        press(48, "\u{19}", .shift)
        let back = splits.selected == split("Robots")?.id
        press(48, "\u{19}", [.control, .shift])
        Debug.check("splits: Tab, ⌃Tab, ⇧Tab, ⌃⇧Tab", first && second && around && back && splits.selected == split("Newsletters")?.id)
        press(38, "j")
        let opened = await Debug.wait(seconds: 3) { session.selectedMessageID != nil }
        let isFromTab = session.selectedMessageID.map(ids.contains) == true
        press(48, "\t")
        Debug.check("splits: J opens the first of the tab, another tab closes it", opened && isFromTab && session.selectedMessageID == nil)
        await settled()
    }

    func arriving() async {
        await show(nil)
        let count = splits.unreadCount(of: split("Newsletters")?.id), posted = center.posted.count
        let header = ["List-Id: <weekly.lists.example>", "List-Unsubscribe: <https://lists.example/off>"]
        await deliver("Debug digest 3", from: digest, headerLines: header)
        let isCounted = await Debug.wait(seconds: 20) { splits.unreadCount(of: split("Newsletters")?.id) == count + 1 }
        let isLoud = await Debug.wait(seconds: 5) { isPosted("Debug digest 3") }
        Debug.check("splits: new mail goes to its tab and is counted", isCounted && !isListed("Debug digest 3"), "\(count) → \(splits.unreadCount(of: split("Newsletters")?.id))")
        Debug.check("splits: with a notification", isLoud && center.posted.count > posted)

        if var news = split("Newsletters") { news.notifies = false; await splits.save(news) }
        await deliver("Debug digest 4", from: digest, headerLines: header)
        await deliver("Debug letter", from: writer)
        let letter = await Debug.wait(seconds: 20) { isPosted("Debug letter") }
        try? await Task.sleep(for: .seconds(1))
        Debug.check("splits: a silent one has no notifications", letter && !isPosted("Debug digest 4"))
        if let key = session.senderKey(digest) {
            session.setNotification(.always, for: [key])
            try? await Task.sleep(for: .milliseconds(500))
            await deliver("Debug digest 5", from: digest, headerLines: header)
            Debug.check("splits: unless the sender is always announced", await Debug.wait(seconds: 20) { isPosted("Debug digest 5") })
            session.setNotification(nil, for: [key])
        }

        // From the notification to the message in its tab.
        if let id = splits.tab(split("Newsletters")?.id)?.messages.first {
            session.openFromInbox(id)
            Debug.check("splits: a notification opens the tab of its message", await Debug.wait(seconds: 10) { session.selectedMessageID == id && splits.selected == split("Newsletters")?.id })
        }
        session.selectedMessageID = nil
        await settled()
    }

    func unread() async {
        await deliver("Debug unread 1", from: writer)
        await deliver("Debug unread 2", from: writer)
        await session.saveSplit(InboxSplit(name: "Unread", query: "is:unread from:nina"), opens: true)
        let here = await Debug.wait(seconds: 20) { isListed("Debug unread 1") && isListed("Debug unread 2") }
        guard here, let row = row("Debug unread 1"), let next = self.row("Debug unread 2") else { return Debug.check("splits: unread mail", false) }
        session.selectedMessageID = row.id
        let isRead = await Debug.wait(seconds: 5) { self.row("Debug unread 1")?.isRead == true && splits.tab(splits.selected)?.messages.contains(row.id) == false }
        try? await Task.sleep(for: .seconds(1))
        let stays = isListed("Debug unread 1") && session.selectedMessageID == row.id
        session.selectedMessageID = next.id
        let leaves = await Debug.wait(seconds: 8) { !isListed("Debug unread 1") }
        Debug.check("splits: the open message stays until it is left", isRead && stays && leaves && isListed("Debug unread 2"), "read=\(isRead) stays=\(stays) leaves=\(leaves)")
        session.selectedMessageID = nil
        await settled()
        if let id = split("Unread")?.id { splits.remove(id) }
        Debug.check("splits: a deleted one gives its place to Main", await Debug.wait(seconds: 5) { split("Unread") == nil && splits.selected == nil && isListed("Debug unread 1") })
    }

    func actions() async {
        await show("Newsletters")
        press(0, "a", .command)
        let chosen = session.selection.count
        Debug.check("splits: ⌘A takes the tab", chosen == list.sections.flatMap(\.rows).count && chosen >= 4, "\(chosen)")
        session.selectAllRows()
        await Debug.pause()
        Debug.check("splits: so does Select All in the mailbox", session.selection.count == chosen, "\(session.selection.count)")
        press(53, "\u{1B}")

        let others = splits.unreadCount(of: nil), unread = splits.unreadCount(of: splits.selected)
        session.markAllRead()
        let isRead = await Debug.wait(seconds: 5) { splits.unreadCount(of: splits.selected) == 0 && list.rows.allSatisfy(\.isRead) }
        Debug.check("splits: Mark All as Read is for the tab", unread > 0 && isRead && splits.unreadCount(of: nil) == others && !session.canMarkAllRead,
                    "\(unread), main \(others) → \(splits.unreadCount(of: nil)), \(session.actionToast?.text ?? "-")")
        press(6, "z", .command)
        Debug.check("splits: and ⌘Z takes it back", await Debug.wait(seconds: 5) { splits.unreadCount(of: splits.selected) == unread })
        await settled()

        press(7, "x")
        press(125, "\u{F701}", .shift)
        let two = session.selection.count == 2, before = list.rows.count
        press(14, "e")
        let isGone = await Debug.wait(seconds: 5) { list.rows.count == before - 2 && splits.tab(splits.selected)?.messages.count == before - 2 }
        press(6, "z", .command)
        let isBack = await Debug.wait(seconds: 10) { list.rows.count == before }
        Debug.check("splits: actions on several in a tab, and back", two && isGone && isBack, "\(two) \(isGone) \(isBack)")
        await settled()
    }

    func returning() async {
        await show("Newsletters")
        guard let row = list.sections.flatMap(\.rows).last else { return Debug.check("splits: a snoozed message", false) }
        session.snooze([row.id], until: Date().addingTimeInterval(3))
        let gone = await Debug.wait(seconds: 2.5) { !ids.contains(row.id) }
        let isBack = await Debug.wait(seconds: 10) { list.sections.first?.rows.first?.id == row.id }
        await show(nil)
        let isElsewhere = !ids.contains(row.id)
        Debug.check("splits: back from snooze, at the top of its own tab only", gone && isBack && isElsewhere, "\(gone) \(isBack) \(isElsewhere)")
        await settled()
    }

    func searching() async {
        await show(nil)
        session.search.query = "from:nina"
        _ = await Debug.wait(seconds: 5) { !session.search.results.isEmpty }
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-search")
        let isHidden = !session.isShowingSplits && session.canSaveSearchAsSplit
        session.saveSearchAsSplit()
        let query = splits.editing?.query
        splits.editing = nil
        await Debug.pause()
        await session.saveSplit(InboxSplit(name: "Nina", query: query ?? "", color: 3), opens: true)
        let isOpen = await Debug.wait(seconds: 5) { session.isShowingSplits && splits.selected == split("Nina")?.id && isListed("Debug letter") }
        Debug.check("splits: a search becomes a tab", isHidden && query == "from:nina" && isOpen, "\(query ?? "-")")
        Debug.check("splits: VIPs, newsletters and invitations can be searched for", await finds("is:newsletter", "Debug digest 1"))
        session.search.clear()
    }

    private func finds(_ query: String, _ subject: String) async -> Bool {
        session.search.query = query
        return await Debug.wait(seconds: 5) { session.search.results.contains { $0.row.subject == subject } }
    }

    func commands() async {
        await inbox()
        guard let context = CommandContext(model) else { return Debug.check("splits: commands", false) }
        let all = CommandRegistry.all, ids = all.map(\.id) + CommandRegistry.providers.flatMap { $0(context) }.map(\.id)
        let own = ["split.new", "split.edit", "split.delete", "split.next", "split.previous", "split.saveSearch"]
        Debug.check("splits: the commands are registered, once each", own.allSatisfy(ids.contains) && Set(ids).count == ids.count)
        let going = CommandRegistry.providers.flatMap { $0(context) }.filter { $0.title.hasPrefix("Go to Split") }
        going.first { $0.title.contains("Robots") }?.perform(in: model)
        let isThere = await Debug.wait(seconds: 3) { splits.selected == split("Robots")?.id }
        Debug.check("splits: “Go to Split” in the palette", going.count == splits.order.count && isThere, "\(going.map(\.title))")
        all.first { $0.id == "split.edit" }?.perform(in: model)
        Debug.check("splits: the command edits the open one", splits.editing?.name == "Robots")
        splits.editing = nil
        await Debug.pause()
        all.first { $0.id == "split.delete" }?.perform(in: model)
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-delete")
        Debug.check("splits: deleting asks first", splits.deletion?.name == "Robots" && split("Robots") != nil)
        splits.deletion = nil
        _ = await Debug.wait(seconds: 3) { Debug.mainWindow?.attachedSheet == nil }
    }

    func changes() async {
        guard let robots = split("Robots"), let news = split("Newsletters") else { return Debug.check("splits: order", false) }
        await show("Newsletters")
        let digests = Set(list.rows.filter { $0.from.first?.email == digest.email }.map(\.id))
        splits.move(robots.id, to: news.id)
        let isFirst = await Debug.wait(seconds: 5) {
            splits.splits.first?.id == robots.id && digests.isSubset(of: splits.tab(robots.id)?.messages ?? []) && !isListed("Debug digest 1")
        }
        Debug.check("splits: moved to the front, it takes what it finds", !digests.isEmpty && isFirst, "\(digests.count)")
        splits.move(robots.id, by: 1)
        _ = await Debug.wait(seconds: 5) { splits.splits.first?.id == news.id && splits.tab(news.id)?.messages.isEmpty == false }

        var both = robots
        both.keepsInMain = true
        await splits.save(both)
        await show(nil)
        let isKept = await Debug.wait(seconds: 5) { isListed("Debug build") }
        await splits.save(robots)
        Debug.check("splits: one can leave its mail in Main too", isKept)

        var broken = robots
        broken.query = "in:nowhere"
        await splits.save(broken)
        let isEmpty = await Debug.wait(seconds: 5) { splits.problems[robots.id] != nil && splits.tab(robots.id)?.messages.isEmpty == true && isListed("Debug build") }
        await splits.save(robots)
        Debug.check("splits: a query that can find nothing says so", isEmpty)
    }

    func look() async {
        for (index, suggestion) in SplitSuggestion.all(domain: "example.com").enumerated() where split(suggestion.title) == nil {
            await session.saveSplit(InboxSplit(name: index == 0 ? "A Split with Quite a Long Name" : suggestion.title, query: suggestion.query, icon: suggestion.icon, color: suggestion.color), opens: false)
        }
        await show(nil)
        guard let window = Debug.mainWindow else { return }
        let old = window.frame
        Debug.snapshotWindows(named: "splits-many")
        window.setFrame(NSRect(x: old.minX, y: old.minY, width: window.minSize.width, height: old.height), display: true)
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-narrow")
        await show(splits.splits.last?.name)
        let strip = Debug.views(NSScrollView.self, in: window.contentView).first { $0.frame.height < 40 && ($0.documentView?.frame.width ?? 0) > $0.frame.width + 1 }
        Debug.check("splits: the open tab is scrolled to", (strip?.contentView.bounds.minX ?? 0) > 100, "\(strip?.contentView.bounds ?? .zero) of \(strip?.documentView?.frame ?? .zero)")
        Debug.snapshotWindows(named: "splits-narrow-last")
        await Debug.snapshotDark(named: "splits-narrow-last-dark")
        window.setFrame(old, display: true)
        await Debug.pause()
        Debug.log("time of the division: \(splits.debugTime.map { "\($0)" } ?? "-")")
    }

    func settings() async {
        guard let main = Debug.mainWindow, let comma = Debug.key(43, ",", .command, in: main) else { return Debug.check("splits: settings", false) }
        model.settingsPane = .smartInbox
        _ = NSApp.mainMenu?.performKeyEquivalent(with: comma)
        guard await Debug.wait(seconds: 5, { Debug.settingsWindow != nil }), let window = Debug.settingsWindow else { return Debug.check("splits: settings", false) }
        window.setContentSize(NSSize(width: 860, height: 1000))
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-settings")
        await Debug.snapshotDark(named: "splits-settings-dark")
        _ = await Debug.openSettings(.shortcuts, in: window)
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-shortcuts")
        window.close()
        for split in splits.splits { splits.remove(split.id) }
        await inbox()
        Debug.check("splits: without them Inbox is whole again", await Debug.wait(seconds: 5) { splits.splits.isEmpty && splits.tabs == nil && isListed("Debug build") && isListed("Debug digest 1") })
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-gone")
    }

    func accounts() async {
        _ = await Debug.wait(seconds: 10) { model.sessions.count > 1 }
        guard let other = model.sessions.first(where: { $0 !== session }) else { return Debug.check("splits: a second mailbox", false) }
        await inbox()
        await session.saveSplit(InboxSplit(name: "Mine", query: "from:e", icon: "star", color: 2), opens: true)
        _ = await Debug.wait(seconds: 5) { splits.tab(splits.selected) != nil }
        model.show(other)
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-other-account")
        let isApart = other.splits.splits.isEmpty && !other.isShowingSplits
        await other.saveSplit(InboxSplit(name: "Theirs", query: "is:unread"), opens: true)
        let own = splits.splits.map(\.name) == ["Mine"] && other.splits.splits.map(\.name) == ["Theirs"]
        model.show(session)
        await Debug.pause()
        Debug.snapshotWindows(named: "splits-first-account")
        Debug.check("splits: every mailbox has its own, and its own open tab", isApart && own && splits.selected == split("Mine")?.id && other.splits.selected != nil)
        if let context = CommandContext(model) {
            let ids = CommandRegistry.providers.flatMap { $0(context) }.map(\.id)
            Debug.check("splits: the commands of several mailboxes are apart", Set(ids).count == ids.count)
        }
    }
}
#endif
