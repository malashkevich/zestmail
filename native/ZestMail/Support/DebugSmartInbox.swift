#if DEBUG
import AppKit
import SwiftUI
import ZestCore
import ZestEngine
import ZestSearch
import ZestSmartInbox
import ZestStore

// `-debug-smart-inbox`: the sections of a Smart inbox in the real window. What goes where, a whole section marked as read and
// taken back, how a conversation that was read leaves its section, decisions made by hand, and that all of it holds inside a
// split. Meant for the demo: `-fake` (labels) and `-fake-folders` (folders).
//
// What moves on the screen is checked as a state: the order of rows before, during and after. For the eye there are series of
// pictures of the list, `film-*`.
extension DebugSupport {
    /// The middle of the first conversation in Inbox, from the top of the window: under the search, the switch and the header
    /// of the first section.
    static let firstRowY: CGFloat = 166
    /// How far apart the rows of the list are.
    static let rowHeight: CGFloat = 80

    static func smartInboxScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session,
              let fake = model.environment.fakeConnector?.backend, let window = mainWindow else { return check("smart: demo", false) }
        NSApp.appearance = NSAppearance(named: .aqua)
        model.section = .mail
        check("smart: the demo is loaded", await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil })
        let key = PretendKey(window)
        // A window behind the others would get its frames and its delays late.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "self-check")
        defer {
            key.restore()
            ProcessInfo.processInfo.endActivity(activity)
        }
        let scene = SmartInboxScene(model: model, session: session, fake: fake, window: window)
        await scene.sections()
        await scene.categories()
        await scene.sectionRead()
        await scene.reading()
        await scene.leaving()
        await scene.byHand()
        await scene.ranking()
        await scene.stillness()
        await scene.classic()
        await scene.insideSplit()
        await scene.looks()
        NSApp.appearance = nil
        log("DONE")
    }
}

@MainActor
private struct SmartInboxScene {
    typealias Debug = DebugSupport
    let model: AppModel
    let session: MailSession
    let fake: FakeBackend
    let window: NSWindow

    private let robot = EmailAddress(name: "Debug Robot", email: "alerts@robots.example")
    private let writer = EmailAddress(name: "Nina Newcomer", email: "nina@newcomer.example")
    private let shop = EmailAddress(name: "Debug Shop", email: "hello@shop.example")
    private let bulk = ["List-Id: <letters.shop.example>", "List-Unsubscribe: <https://shop.example/off>"]

    private var list: MessageListModel { session.messageList }
    private func kind(_ subject: String) -> InboxGroup? { list.sections.first { $0.rows.contains { $0.subject == subject } }?.kind }
    private func row(_ subject: String) -> MessageRow? { list.sections.lazy.flatMap(\.rows).first { $0.subject == subject } }
    private func keys(_ kind: InboxGroup) -> [ConversationKey] { list.section(kind)?.rows.map(list.key(of:)) ?? [] }
    private var summary: String { list.sections.map { "\($0.kind.rawValue):\($0.rows.count)" }.joined(separator: " ") }
    /// The rows of each section, to compare the list with what it was.
    private var arrangement: [InboxGroup: [ConversationKey]] { Dictionary(uniqueKeysWithValues: list.sections.map { ($0.kind, keys($0.kind)) }) }

    private func deliver(_ subject: String, from sender: EmailAddress, headerLines: [String] = [], isFlagged: Bool = false, replyingTo parent: RemoteMessageID? = nil) async -> RemoteMessageID? {
        do {
            return try await fake.deliver(from: sender, subject: subject, text: "Hello.", isFlagged: isFlagged, replyingTo: parent, headerLines: headerLines)
        } catch { Debug.check("deliver \(subject)", false, "\(error)"); return nil }
    }

    private func press(_ code: UInt16, _ characters: String) {
        guard let event = Debug.key(code, characters, in: window) else { return }
        window.makeFirstResponder(nil)
        if !session.handleKey(event, in: window) { Debug.log("key \(characters) was not handled") }
    }

    /// A real click. The point is counted from the top left corner of the window.
    private func click(_ point: CGPoint) async {
        guard let content = window.contentView else { return }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x, y: content.bounds.height - point.y), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
            NSApp.postEvent(event, atStart: false)
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    private func settled() async { _ = await Debug.wait(seconds: 20) { session.pendingActionCount == 0 } }

    private func close() async {
        session.selectedMessageID = nil
        try? await Task.sleep(for: Motion.settleDelay + .milliseconds(400))
    }

    private func inbox() async {
        session.search.clear()
        session.openInbox()
        _ = await Debug.wait(seconds: 10) { list.isInbox && list.state == .loaded && !list.isOpening }
    }

    /// Pictures of the list while something moves in it, with the milliseconds since the start in their names.
    private func film(_ name: String, seconds: Double = 0.7) async {
        let clock = ContinuousClock(), start = clock.now
        var pictures: [(time: Int, image: CGImage)] = []
        guard WindowCamera.isWorking else {
            Debug.log("no film \(name): the screen is locked")
            try? await Task.sleep(for: .seconds(seconds))
            return
        }
        while clock.now - start < .seconds(seconds) {
            let time = Int((clock.now - start) / .milliseconds(1))
            if let image = WindowCamera.picture(of: window) { pictures.append((time, image)) }
            try? await Task.sleep(for: .milliseconds(12))
        }
        for picture in pictures {
            let scale = CGFloat(picture.image.width) / window.frame.width
            let area = CGRect(x: 229 * scale, y: 0, width: 373 * scale, height: CGFloat(picture.image.height))
            guard let image = picture.image.cropping(to: area) else { continue }
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: Debug.outputFolder.appendingPathComponent(String(format: "film-\(name)-%04d.png", picture.time)))
        }
    }

    // MARK: - Steps

    func sections() async {
        await inbox()
        await Debug.pause()
        Debug.check("smart: the five sections, from top to bottom", list.isSmart && list.sections.map(\.kind) == [.important, .people, .notifications, .newsletters, .seen], summary)
        let isApart = list.sections.allSatisfy { section in section.rows.allSatisfy { section.kind == .seen ? $0.isRead : !$0.isRead } }
        let isMarked = list.section(.seen)?.rows.allSatisfy { list.classifications[$0.id] != nil } == true
        Debug.check("smart: unread mail is in its category, the rest is in Seen", isApart && isMarked)
        Debug.snapshotWindows(named: "smart-inbox")
        await Debug.snapshotDark(named: "smart-inbox-dark")
    }

    func categories() async {
        _ = await deliver("Debug person", from: writer)
        _ = await deliver("Debug alert", from: robot)
        _ = await deliver("Debug letter", from: shop, headerLines: bulk)
        _ = await deliver("Debug flagged alert", from: robot, isFlagged: true)
        // The demo user has written to them.
        _ = await deliver("Debug list of a friend", from: EmailAddress(name: "Priya Raman", email: "priya@northwind.example"), headerLines: bulk)
        let came = await Debug.wait(seconds: 20) { kind("Debug list of a friend") != nil && kind("Debug letter") != nil }
        let found = ["person", "alert", "letter", "flagged alert", "list of a friend"].map { kind("Debug \($0)") }
        Debug.check("smart: who it is from says where it goes", came && found == [.people, .notifications, .newsletters, .important, .people], "\(found.map { $0?.rawValue ?? "-" })")

        // The filter of the search, asked directly.
        let limits = SearchLimits(conditions: [SearchCondition(.local(.mailingList))])
        let bulkIDs = Set((try? await session.store.searchCandidates(expression: nil, in: session.accountID, limits: limits, recent: 10_000).fetch().messages.map(\.id)) ?? [])
        let known = list.inbox.writtenTo.union(list.inbox.savedContacts)
        let letters = list.conversations.filter { list.classifications[$0.messages[0].id]?.category == .newsletters }.flatMap(\.messages).map(\.id)
        let expected = list.rows.filter { bulkIDs.contains($0.id) && !known.contains($0.from.first?.email.lowercased() ?? "") }.map(\.id)
        Debug.check("smart: Newsletters are what the search calls newsletters", !letters.isEmpty && Set(letters) == Set(expected), "\(letters.count) and \(expected.count) of \(bulkIDs.count)")
    }

    func sectionRead() async {
        await close()
        let before = arrangement, marked = keys(.notifications), seen = keys(.seen)
        Debug.check("smart: a section can be marked as read, Seen cannot", session.canMarkRead(.notifications) && !session.canMarkRead(.seen) && !session.canMarkRead(.new) && marked.count >= 2, summary)
        let command = CommandRegistry.command("list.markRead.notifications")
        Debug.check("smart: there is a command for it", CommandContext(model).map(command.isEnabled) == true)
        command.perform(in: model)
        await film("section")
        let isRead = await Debug.wait(seconds: 5) { list.section(.notifications) == nil }
        let isInSeen = Set(keys(.seen)) == Set(seen + marked) && keys(.people) == before[.people] && keys(.newsletters) == before[.newsletters]
        await settled()
        let sent = await fake.appliedMutations().contains { if case let .setRead(ids, true) = $0 { ids.count >= marked.count } else { false } }
        Debug.check("smart: the section is read in one action, the others stay", isRead && isInSeen && sent, "read=\(isRead) seen=\(isInSeen) sent=\(sent)")
        Debug.check("smart: the banner says what was done", session.lastUndoTitle == "Mark Notifications as Read" && session.actionToast != nil, session.lastUndoTitle ?? "-")
        Debug.snapshotWindows(named: "smart-section-read")
        session.undoLastAction()
        let isBack = await Debug.wait(seconds: 5) { arrangement == before }
        Debug.check("smart: undo brings the section back as it was", isBack, summary)
        await settled()

        // The round button itself, of the first section.
        // Inside the button whether or not a scroller that is always visible takes room at the edge of the column.
        await click(CGPoint(x: 564, y: 108))
        await film("button")
        let isClicked = await Debug.wait(seconds: 5) { list.section(.important) == nil && session.lastUndoTitle == "Mark Important as Read" }
        await settled()
        session.undoLastAction()
        let isUndone = await Debug.wait(seconds: 5) { arrangement == before }
        await settled()
        Debug.check("smart: the round button marks its section", isClicked && isUndone, "\(isClicked) \(isUndone)")
    }

    /// The open conversation stays where it is, then goes to Seen, and nothing else moves.
    func reading() async {
        await close()
        let people = keys(.people), before = arrangement
        guard people.count >= 4, let first = list.section(.people)?.rows.first else { return Debug.check("smart: enough mail from people", false, summary) }
        session.selectedMessageID = first.id
        let isRead = await Debug.wait(seconds: 5) { list.row(for: first.id)?.isRead == true }
        try? await Task.sleep(for: Motion.settleDelay * 2)
        Debug.check("smart: what is being read stays in its place", isRead && arrangement == before)
        press(38, "j")
        let isInstant = session.selectedMessageID == list.section(.people)?.rows[1].id && arrangement == before
        try? await Task.sleep(for: Motion.settleDelay / 2)
        let isWaiting = arrangement == before
        _ = await Debug.wait(seconds: 2) { keys(.people).count < people.count }
        await film("read")
        let after = arrangement
        let isAlone = after[.people] == Array(people.dropFirst()) && after[.seen]?.filter({ $0 != people[0] }) == before[.seen] && after[.seen]?.contains(people[0]) == true
            && after[.notifications] == before[.notifications] && after[.newsletters] == before[.newsletters] && after[.important] == before[.important]
        Debug.check("smart: left, it goes to Seen after a moment, alone", isInstant && isWaiting && isAlone, "instant=\(isInstant) waits=\(isWaiting) alone=\(isAlone)")
        Debug.check("smart: in Seen it keeps what it was", list.classifications[first.id]?.category == .people)

        // Several quick steps: the list must not move under the keys.
        let start = keys(.people), order = session.displayOrder, moves = list.movements
        let clock = ContinuousClock.now
        var isFollowing = true
        for step in 1...3 where step < start.count {
            press(38, "j")
            isFollowing = isFollowing && session.selectedMessageID == order[(order.firstIndex(of: list.section(.people)!.rows[0].id) ?? 0) + step]
        }
        let time = ContinuousClock.now - clock
        Debug.check("smart: the keys never wait for the list", isFollowing && keys(.people) == start && list.movements == moves, "3 steps in \(time)")
        await close()
        // The reader shows the first step of a quick walk and the message it stops on, and here the walk ends with nothing
        // open. So two have been seen: the one that was open and the first step. The ones passed on the way stay unread.
        _ = await Debug.wait(seconds: 2) { keys(.people).count <= start.count - 2 }
        try? await Task.sleep(for: Motion.settleDelay)
        Debug.check("smart: then those that were shown leave together, and those passed by stay",
                    keys(.people) == Array(start.dropFirst(min(2, start.count))), summary)
    }

    /// Archiving takes a row out of the list without showing it in Seen on the way.
    func leaving() async {
        _ = await deliver("Debug to archive", from: writer)
        _ = await Debug.wait(seconds: 20) { kind("Debug to archive") == .people }
        guard let row = row("Debug to archive") else { return Debug.check("smart: a message to archive", false) }
        let moves = list.movements
        session.selectedMessageID = row.id
        _ = await Debug.wait(seconds: 5) { list.row(for: row.id)?.isRead == true }
        session.archive([row.id])
        var places: [InboxGroup?] = []
        async let pictures: Void = film("archive")
        for _ in 0..<60 {
            if places.last != kind("Debug to archive") || places.isEmpty { places.append(kind("Debug to archive")) }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await pictures
        Debug.check("smart: an archived row leaves without a stop in Seen", places.last == .some(nil) && !places.contains(.seen) && list.movements > moves, "\(places.map { $0?.rawValue ?? "gone" })")
        await close()
        session.undoLastAction()
        _ = await Debug.wait(seconds: 5) { kind("Debug to archive") != nil }
        await settled()

        // Folding a section.
        let isOpen = list.section(.seen)?.isCollapsed == false
        list.toggleCollapsed(.people)
        await film("fold")
        let isFolded = list.section(.people)?.isCollapsed == true && list.section(.people)?.rows.allSatisfy { !session.displayOrder.contains($0.id) } == true
        list.toggleCollapsed(.people)
        await Debug.pause()
        Debug.check("smart: a section folds and opens", isOpen && isFolded && list.section(.people)?.isCollapsed == false)
    }

    func byHand() async {
        let first = await deliver("Debug offers", from: shop)
        _ = await Debug.wait(seconds: 20) { kind("Debug offers") == .people }
        guard let first, let row = row("Debug offers") else { return Debug.check("smart: a message to move", false) }
        // A folded section must not swallow what is moved into it.
        list.toggleCollapsed(.newsletters)
        session.setCategory(.newsletters, of: [row.id])
        let isMoved = await Debug.wait(seconds: 3) { kind("Debug offers") == .newsletters && list.section(.newsletters)?.isCollapsed == false }
        let basis = list.classifications[row.id]?.basis
        _ = await deliver("Re: Debug offers", from: writer, replyingTo: first)
        let goesOn = await Debug.wait(seconds: 20) { kind("Re: Debug offers") == .newsletters && kind("Debug offers") == nil }
        Debug.check("smart: moved by hand, the conversation stays there", isMoved && basis == .conversation && goesOn, "moved=\(isMoved) goes on=\(goesOn)")
        if let answer = self.row("Re: Debug offers") { session.setCategory(nil, of: [answer.id]) }
        let isAutomatic = await Debug.wait(seconds: 3) { kind("Re: Debug offers") == .people }

        // Always for the sender: the mail that is here and the mail to come. A decision about one conversation is above it.
        _ = await deliver("Debug offer 2", from: shop)
        _ = await Debug.wait(seconds: 20) { kind("Debug offer 2") == .people }
        guard let second = self.row("Debug offer 2") else { return Debug.check("smart: a second message", false) }
        session.setCategory(.people, of: [second.id])
        _ = await Debug.wait(seconds: 3) { list.classifications[second.id]?.basis == .conversation }
        session.setCategory(.notifications, ofSender: shop, from: second.id)
        let isRule = await Debug.wait(seconds: 3) { kind("Debug offer 2") == .notifications && list.classifications[second.id]?.basis == .sender }
        _ = await deliver("Debug offer 3", from: shop, headerLines: bulk)
        let isForNew = await Debug.wait(seconds: 20) { kind("Debug offer 3") == .notifications }
        session.setCategory(nil, ofSender: shop, from: second.id)
        let isOver = await Debug.wait(seconds: 3) { kind("Debug offer 2") == .people && kind("Debug offer 3") == .newsletters }
        Debug.check("smart: always for a sender, and back to the rules", isAutomatic && isRule && isForNew && isOver, "\(isAutomatic) \(isRule) \(isForNew) \(isOver)")

        // Out of Important: the flag alone would keep it there.
        if let flagged = self.row("Debug flagged alert") {
            session.setCategory(.notifications, of: [flagged.id])
            let isLowered = await Debug.wait(seconds: 3) { kind("Debug flagged alert") == .notifications }
            session.setImportant(flagged.id, true)
            let isRaised = await Debug.wait(seconds: 3) { kind("Debug flagged alert") == .important }
            session.setImportant(flagged.id, nil)
            session.setCategory(nil, of: [flagged.id])
            _ = await Debug.wait(seconds: 3) { list.classifications[flagged.id]?.isManual == false }
            Debug.check("smart: moving takes a conversation out of Important", isLowered && isRaised && kind("Debug flagged alert") == .important, "\(isLowered) \(isRaised)")
        } else { Debug.check("smart: moving takes a conversation out of Important", false) }
    }

    func ranking() async {
        guard let row = row("Debug person"), let letter = self.row("Debug letter") else { return Debug.check("smart: a ranker", false, summary) }
        session.setCategory(.people, of: [letter.id])
        _ = await Debug.wait(seconds: 3) { list.classifications[letter.id]?.basis == .conversation }
        let ids = [row.id, letter.id].map { RemoteMessageID(String($0.rawValue)) }
        list.ranker = { conversation in conversation.contains(where: ids.contains) ? .notifications : nil }
        let isAsked = list.classifications[row.id]?.category == .notifications && list.classifications[row.id]?.basis == .ranker
        let isBelow = list.classifications[letter.id]?.category == .people
        list.ranker = nil
        session.setCategory(nil, of: [letter.id])
        _ = await Debug.wait(seconds: 3) { list.classifications[letter.id]?.basis == .rules }
        Debug.check("smart: a ranker is above the rules and below the user", isAsked && isBelow && list.classifications[row.id]?.category == .people)
    }

    /// The same list opened anew, another one, and older mail appear at once; what happens to a list moves in it.
    func stillness() async {
        await close()
        await settled()
        var moves = list.movements
        for role in [MailboxRole.sent, .archive, .all, .inbox] {
            guard let id = session.sidebar.roleNodes.first(where: { $0.role == role })?.id else { continue }
            session.selectedMailboxID = id
            _ = await Debug.wait(seconds: 10) { list.mailboxID == id && list.state == .loaded && !list.isOpening }
            await Debug.pause()
        }
        let opening = list.movements - moves
        // A mailbox long enough to be loaded in parts.
        var older = 0
        if list.hasMore {
            moves = list.movements
            list.loadMore()
            _ = await Debug.wait(seconds: 10) { !list.isLoadingMore }
            await Debug.pause()
            older = list.movements - moves
        }
        moves = list.movements
        _ = await deliver("Debug arrival", from: writer)
        _ = await Debug.wait(seconds: 20) { kind("Debug arrival") == .people }
        await film("arrival")
        Debug.check("smart: opening a list moves nothing, an arrival does", opening == 0 && older == 0 && list.movements > moves, "opening=\(opening) older=\(older) arrival=\(list.movements - moves)")
    }

    func classic() async {
        await inbox()
        let before = arrangement, moves = list.movements
        CommandRegistry.command("list.classic").perform(in: model)
        let isClassic = await Debug.wait(seconds: 3) { list.sections.map(\.kind) == [.new, .seen] }
        let isStill = list.movements == moves
        let isPlain = list.classifications.isEmpty && list.sections.allSatisfy { $0.isCollapsed == nil } && !session.canMarkRead(.new)
        await Debug.pause()
        Debug.snapshotWindows(named: "smart-classic")
        CommandRegistry.command("list.smart").perform(in: model)
        let isSmart = await Debug.wait(seconds: 3) { list.isSmart }
        await Debug.pause()
        await click(CGPoint(x: 356, y: 65))
        let isClicked = await Debug.wait(seconds: 3) { !list.isSmart }
        await Debug.pause()
        await click(CGPoint(x: 278, y: 65))
        let isBack = await Debug.wait(seconds: 3) { arrangement == before }
        Debug.check("smart: the switch over the list", isSmart && isClicked && isBack)
        Debug.check("smart: Classic is New and Seen, Smart comes back as it was", isClassic && isStill && isPlain && isBack, "\(isClassic) \(isStill) \(isPlain) \(isBack)")
    }

    func insideSplit() async {
        await close()
        await session.saveSplit(InboxSplit(name: "Debugging", query: "subject:debug"), opens: true)
        let isOpen = await Debug.wait(seconds: 10) { session.shownTab?.messages.isEmpty == false && !list.rows.isEmpty }
        await Debug.pause()
        let inside = list.sections.map(\.kind)
        let isWithin = list.sections.flatMap(\.rows).allSatisfy { $0.subject.contains("Debug") }
        Debug.check("smart: a split has the same sections", isOpen && list.isSmart && isWithin && inside.contains(.people) && inside.contains(.notifications), summary)
        Debug.snapshotWindows(named: "smart-split")
        await Debug.snapshotDark(named: "smart-split-dark")
        let marked = keys(.people)
        session.markRead(.people)
        await film("split-section")
        let isRead = await Debug.wait(seconds: 5) { list.section(.people) == nil }
        await settled()
        // The main tab has mail from people too, and it stays unread.
        session.selectSplit(nil)
        _ = await Debug.wait(seconds: 5) { list.rows.allSatisfy { !$0.subject.contains("Debug") } }
        await Debug.pause()
        let isOutside = list.section(.people)?.rows.contains { !$0.isRead } == true
        session.undoLastAction()
        await settled()
        session.openSplit(session.splits.splits.first { $0.name == "Debugging" }?.id)
        let isBack = await Debug.wait(seconds: 5) { keys(.people) == marked }
        Debug.check("smart: a section is read only in the split, and comes back", !marked.isEmpty && isRead && isOutside && isBack, "\(isRead) \(isOutside) \(isBack)")

        // From one tab to another and back.
        await close()
        let moves = list.movements
        for id in [nil, session.splits.splits.first { $0.name == "Debugging" }?.id] {
            session.openSplit(id)
            _ = await Debug.wait(seconds: 5) { list.place.split == id && !list.rows.isEmpty }
            await Debug.pause()
        }
        Debug.check("smart: another tab appears at once", list.movements == moves && keys(.people) == marked, "\(list.movements - moves)")

        // Reading in a split.
        guard let first = list.section(.people)?.rows.first else { return Debug.check("smart: reading in a split", false) }
        session.selectedMessageID = first.id
        _ = await Debug.wait(seconds: 5) { list.row(for: first.id)?.isRead == true }
        let isHeld = keys(.people) == marked
        session.selectedMessageID = nil
        await film("split-read", seconds: 1.2)
        await close()
        Debug.check("smart: what was read in a split goes to its Seen", isHeld && keys(.people) == Array(marked.dropFirst()) && keys(.seen).contains(marked[0]))
        if let id = session.splits.splits.first(where: { $0.name == "Debugging" })?.id { session.splits.remove(id) }
        _ = await Debug.wait(seconds: 5) { !session.isShowingSplits && list.rows.contains { !$0.subject.contains("Debug") } }
    }

    func looks() async {
        await inbox()
        session.selectedMessageID = list.section(.people)?.rows.first?.id
        try? await Task.sleep(for: .seconds(1))
        Debug.snapshotWindows(named: "smart-open")
        let density = session.preferences.value.listDensity
        session.preferences.value.listDensity = .compact
        await Debug.pause()
        Debug.snapshotWindows(named: "smart-compact")
        session.preferences.value.listDensity = density
        await close()
    }
}

/// What the window server shows of a window of this app. `cacheDisplay` draws a view as it will be when it has stopped, so
/// it is of no use for motion. The function is not in the headers any more but still there; for its own windows an app needs no
/// permission.
@MainActor
private enum WindowCamera {
    /// With the screen locked every picture is empty and takes a second to get.
    static var isWorking: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool != true }

    private typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private static let create: Create? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage").map { unsafeBitCast($0, to: Create.self) }

    static func picture(of window: NSWindow) -> CGImage? {
        let onlyThisWindow: UInt32 = 1 << 3, withoutShadow: UInt32 = 1 << 0
        return create?(.null, onlyThisWindow, UInt32(window.windowNumber), withoutShadow)?.takeRetainedValue()
    }
}
#endif
