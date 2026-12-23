#if DEBUG
import AppKit
import ZestCore
import ZestDesktop
import ZestEngine
import ZestHubspot
import ZestSearch
import ZestStore
import Foundation
import Security
import SwiftUI
import WebKit

// Only for the debug build: self-checks that cannot be done from outside (a window snapshot without the screen
// recording permission, Keychain from inside the sandbox). The results are written to the app's temporary
// folder (inside the sandbox container).
@MainActor
enum DebugSupport {
    static var outputFolder: URL {
        let arguments = ProcessInfo.processInfo.arguments
        return FileManager.default.temporaryDirectory.appendingPathComponent(
            "zestmail-debug" + (arguments.contains("-fake-folders") ? "-folders" : "") + (arguments.contains("-fake-accounts") ? "-accounts" : ""),
            isDirectory: true)
    }

    private static var hasRun = false

    /// Called every time the main window appears; the scenarios run once per launch.
    static func run(model: AppModel, arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard !hasRun else { return }
        hasRun = true
        if arguments.contains("-debug-keychain-selftest") { keychainSelfTest() }
        if arguments.contains("-debug-live-send") { Task { await liveSend(model: model) } }
        if arguments.contains("-debug-calendar") { Task { await calendarSnapshots(model: model) } }
        if arguments.contains("-debug-snapshot") { watchOutsideInput() }
        if arguments.contains("-debug-snapshot") { Task { await snapshots(model: model, arguments: arguments) } }
    }

    /// `-debug-snapshot`: a self-check scenario with window snapshots. The results are `PASS`/`FAIL` lines in
    /// log.txt.
    ///
    /// With `-fake`/`-fake-folders` the scenario also plays the "outside world": turns the network off,
    /// delivers a message. On a real mailbox only harmless steps run (reading, snapshots, search). With
    /// `-fake-accounts` only the part about several mailboxes runs; without it that part comes last.
    private static func snapshots(model: AppModel, arguments: [String]) async {
        try? FileManager.default.removeItem(at: outputFolder)
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        let launched = ContinuousClock.now
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session else {
            snapshotWindows(named: "signin")
            return
        }
        if arguments.contains("-fake-accounts"), let connector = model.environment.fakeConnector {
            NSApp.appearance = NSAppearance(named: .aqua)
            await accounts(model: model, connector: connector)
            if arguments.contains("-debug-snapshot-signin") { await signOutOfAll(model: model) }
            NSApp.appearance = nil
            return log("DONE")
        }
        let fake = model.environment.fakeConnector?.backend
        let list = session.messageList
        if arguments.contains("-debug-snapshot-conversation"), let fake {
            _ = await wait(seconds: 10) { !list.rows.isEmpty && session.status.lastSyncedAt != nil }
            await conversation(session: session, fake: fake)
            NSApp.appearance = nil
            return log("DONE")
        }
        let listed = await wait(seconds: 20) { !list.rows.isEmpty }
        check("list appears", listed, "rows=\(list.rows.count) after \(ContinuousClock.now - launched)")
        log("sidebar roles=\(session.sidebar.roleNodes.map { "\($0.title):\($0.unreadCount)" }) "
            + "user=\(session.sidebar.userNodes.map(\.title)) selected=\(session.selectedMailboxTitle) "
            + "status=\(session.status.connection) pending=\(session.pendingActionCount)")

        if let center = model.environment.notifications as? FakeNotificationCenter {
            _ = await wait(seconds: 10) { session.status.lastSyncedAt != nil }
            check("first load is silent", center.posted.isEmpty, "posted=\(center.posted.count)")
        }

        NSApp.appearance = NSAppearance(named: .aqua)
        try? await Task.sleep(for: .seconds(1))
        snapshotWindows(named: "light-empty")

        // Arrow keys: without a selection ↓ selects the first row in display order, then one at a time.
        session.selectAdjacentMessage(1)
        let first = session.selectedMessageID
        session.selectAdjacentMessage(1)
        let second = session.selectedMessageID
        session.selectAdjacentMessage(-1)
        let order = session.displayOrder
        check("arrow keys", first == order.first && second == order.dropFirst().first && session.selectedMessageID == first)
        session.selectedMessageID = nil

        // Opening a message: the body from the database or the server, marking as read through the queue.
        let target = list.rows.first { !$0.isRead && $0.hasAttachments } ?? list.rows.first { !$0.isRead } ?? list.rows.first
        guard let target else { return }
        session.selectedMessageID = target.id
        let opened = await wait(seconds: 15) { if case .loaded = session.reader.state { true } else { false } }
        check("message opens", opened, "subject=\(target.subject.prefix(40))")
        snapshotWindows(named: "light")
        await snapshotWebView(named: "light")
        if fake != nil {
            let read = await wait(seconds: 5) { session.row(for: target.id)?.isRead == true }
            let sent = await wait(seconds: 10) { session.pendingActionCount == 0 }
            let applied = await fake?.appliedMutations() ?? []
            check("mark read on open", read && sent && applied.contains { if case .setRead(_, true) = $0 { true } else { false } },
                  "read=\(read) sent=\(sent) server=\(applied.count)")
        }

        if let fake {
            // The flag: at once in the database, then on the server.
            let wanted = !(session.row(for: target.id)?.isFlagged ?? false)
            session.toggleFlagged(target.id)
            let flagged = await wait(seconds: 3) { session.row(for: target.id)?.isFlagged == wanted }
            _ = await wait(seconds: 10) { session.pendingActionCount == 0 }
            let onServer = await fake.appliedMutations().contains { $0 == .setFlagged([], wanted) || {
                if case let .setFlagged(_, value) = $0 { value == wanted } else { false } }($0) }
            check("flag", flagged && onServer, "wanted=\(wanted) local=\(flagged) server=\(onServer)")

            // Without a network: archiving applies at once and waits in the queue.
            await fake.setPersistentFailure(.offline)
            let before = list.rows.count
            session.archive([target.id])
            let left = await wait(seconds: 3) { list.row(for: target.id) == nil }
            let queued = await wait(seconds: 3) { session.pendingActionCount > 0 }
            let moved = session.selectedMessageID != target.id && session.selectedMessageID != nil
            let offline = await wait(seconds: 10) { session.status.connection == .offline }
            check("offline archive", left && queued && moved && offline,
                  "left=\(left) rows=\(before)->\(list.rows.count) queued=\(session.pendingActionCount) "
                  + "selectionMoved=\(moved) status=\(session.status.connection)")
            try? await Task.sleep(for: .seconds(1))
            snapshotWindows(named: "light-offline")

            // The network is back: the queue goes by itself.
            await fake.clearFailures()
            await session.engine.networkBecameAvailable()
            let drained = await wait(seconds: 15) { session.pendingActionCount == 0 }
            let archived = await fake.appliedMutations().contains { if case .archive = $0 { true } else { false } }
            check("queue drains when online", drained && archived && list.row(for: target.id) == nil,
                  "drained=\(drained) server=\(archived) status=\(session.status.connection)")

            // New mail comes by itself, without a manual refresh.
            let subject = "Debug delivery \(Int(Date().timeIntervalSince1970))"
            _ = try? await fake.deliver(subject: subject, text: "Пришло само. Привет из сценария.")
            let arrived = await wait(seconds: 20) { list.rows.contains { $0.subject == subject } }
            check("new mail arrives by itself", arrived)

            // Trash.
            if let victim = list.rows.first(where: { $0.subject == subject }) {
                session.trash([victim.id])
                let gone = await wait(seconds: 3) { list.row(for: victim.id) == nil }
                _ = await wait(seconds: 10) { session.pendingActionCount == 0 }
                let trashed = await fake.appliedMutations().contains { if case .trash = $0 { true } else { false } }
                check("trash", gone && trashed, "local=\(gone) server=\(trashed)")
            }
        }

        if let fake {
            await composing(session: session, fake: fake)
            await smartInbox(session: session, fake: fake)
            await searching(session: session, fake: fake)
            if let hubspot = model.environment.fakeHubspot { await crm(session: session, server: hubspot) }
            await conversation(session: session, fake: fake)
            await desktop(model: model, session: session, fake: fake)
        }

        // Search in the local database.
        for text in searchProbes(arguments: arguments, fake: fake != nil) {
            // The previous results stay on the screen until new ones arrive, so clear them first.
            session.search.query = ""
            _ = await wait(seconds: 2) { session.search.results.isEmpty }
            let started = ContinuousClock.now
            session.search.query = text
            let found = await wait(seconds: 5) { !session.search.results.isEmpty }
            check("search “\(text)”", found, "results=\(session.search.results.count) in \(ContinuousClock.now - started) "
                  + "top=\(session.search.results.first?.row.subject.prefix(40) ?? "-")")
        }
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "light-search")
        await snapshotWebView(named: "light-search")
        session.search.query = ""

        if let remote = list.rows.first(where: { $0.subject.contains("getaway") }) {
            session.selectedMessageID = remote.id
        } else {
            session.selectAdjacentMessage(1)
        }
        try? await Task.sleep(for: .seconds(2))
        snapshotWindows(named: "light-remote")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        try? await Task.sleep(for: .seconds(2))
        snapshotWindows(named: "dark")
        NSApp.appearance = NSAppearance(named: .aqua)
        if let connector = model.environment.fakeConnector { await accounts(model: model, connector: connector) }
        if arguments.contains("-debug-snapshot-signin") && fake != nil { await signOutOfAll(model: model) }
        NSApp.appearance = nil
        log("DONE")
    }

    /// The scenario runs on a desktop someone may be using: a click or a key that lands in its windows changes the
    /// outcome. Only the kind of event is logged, never what was typed.
    private static func watchOutsideInput() {
        _ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { event in
            // Events from the keyboard and the mouse have the state of the hardware as their source (1); the
            // scenario makes its own events without it.
            let source = event.cgEvent?.getIntegerValueField(.eventSourceStateID) ?? -1
            if source == 1 { log("outside input: \(event.type == .keyDown ? "key" : "click")") }
            return event
        }
    }

    private static func signOutOfAll(model: AppModel) async {
        for session in model.sessions { await model.signOut(of: session) }
        try? await Task.sleep(for: .seconds(1))
        let isSignedOut = if case .signedOut = model.phase { true } else { false }
        check("accounts: the last sign-out leads to the sign-in screen", isSignedOut && NSApp.dockTile.badgeLabel == nil)
        snapshotWindows(named: "signin")
        guard model.signIn.providers.count > 1 else { return }
        model.signIn.choose(model.signIn.providers[1])
        guard let form = model.signIn.form else { return check("signin: the form", false) }
        form.email = DemoPasswordConnector.email
        form.emailEntered()
        _ = await wait(seconds: 5) { form.isSettled }
        form.password = "right"
        form.showsServers = true
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "signin-password")
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.isMailWindow }) {
            let frame = window.frame
            window.setContentSize(NSSize(width: 900, height: 520))
            try? await Task.sleep(for: .milliseconds(400))
            snapshotWindows(named: "signin-small")
            window.setFrame(frame, display: true)
        }
        model.signIn.run { try await form.signIn() }
        check("signin: the first mailbox opens with a password", await wait(seconds: 8) { model.session?.messageList.rows.isEmpty == false })
    }

    /// Several mailboxes: adding, switching, what each one keeps to itself, background work, signing in again,
    /// signing out of one.
    private static func accounts(model: AppModel, connector: FakeConnector) async {
        guard let center = model.environment.notifications as? FakeNotificationCenter, let work = model.sessions.first else {
            return check("accounts: demo", false)
        }
        let workServer = connector.mailboxes[0].backend, homeServer = connector.mailboxes[1].backend, homeEmail = connector.mailboxes[1].email
        func home() -> MailSession? { model.sessions.first { $0.email == homeEmail } }
        func inbox(_ session: MailSession) -> MailboxNode? { session.sidebar.roleNodes.first { $0.role == .inbox } }
        func badge() async -> Bool {
            await wait(seconds: 5) {
                let sum = model.sessions.reduce(0) { $0 + (inbox($1)?.unreadCount ?? 0) }
                return NSApp.dockTile.badgeLabel == DockBadge.text(unread: sum)
                    && model.sessions.allSatisfy { model.unread(in: $0) == inbox($0)?.unreadCount ?? 0 }
            }
        }

        if let waiting = home(), waiting.needsSignIn {
            // `-fake-persist -fake` after `-fake-persist -fake-accounts`: in the database, but without credentials.
            model.show(waiting)
            let readable = await wait(seconds: 10) { !waiting.messageList.rows.isEmpty }
            try? await Task.sleep(for: .milliseconds(500))
            snapshotWindows(named: "accounts-no-credentials")
            model.signInAgain(to: waiting)
            let back = await wait(seconds: 10) { home().map { !$0.needsSignIn && $0.status.connection == .online } ?? false }
            check("accounts: a mailbox without credentials stays and comes back", readable && back && model.sessions.count == 2, "readable=\(readable) back=\(back)")
        }
        if home() == nil {
            let before = work.selectedMailboxID
            addDemoMailbox(model)
            try? await Task.sleep(for: .milliseconds(500))
            snapshotWindows(named: "accounts-adding")
            let working = model.signIn.isWorking && model.session === work
            model.cancelAddingAccount()
            try? await Task.sleep(for: .milliseconds(1200))
            check("accounts: adding is cancelled", working && model.sessions.count == 1 && !model.isAddingAccount && work.selectedMailboxID == before)

            await connector.failNextSignIn(with: BackendError.offline)
            addDemoMailbox(model)
            let failed = await wait(seconds: 5) { model.signIn.error != nil && !model.signIn.isWorking }
            try? await Task.sleep(for: .milliseconds(400))
            snapshotWindows(named: "accounts-add-error")
            model.signIn.retry()
            let added = await wait(seconds: 5) { home() != nil && !model.isAddingAccount }
            check("accounts: a mailbox is added after an error", failed && added && model.session === home() && model.sessions.map(\.email).last == homeEmail)
            try? await Task.sleep(for: .milliseconds(600))
        }
        guard let personal = home() else { return check("accounts: two mailboxes", false) }
        model.show(work)
        let loaded = await wait(seconds: 20) {
            !work.messageList.rows.isEmpty && !personal.messageList.rows.isEmpty && personal.status.lastSyncedAt != nil && work.status.lastSyncedAt != nil
        }
        check("accounts: both are loaded, in order", loaded && model.sessions.map(\.accountID.rawValue) == model.sessions.map(\.accountID.rawValue).sorted())
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "accounts-first")

        // Lists, counters.
        let workSubjects = Set(await workServer.headersByMailbox().values.joined().map(\.subject))
        let homeSubjects = Set(await homeServer.headersByMailbox().values.joined().map(\.subject))
        check("accounts: lists don't mix", work.messageList.rows.allSatisfy { workSubjects.contains($0.subject) }
              && personal.messageList.rows.allSatisfy { homeSubjects.contains($0.subject) && !workSubjects.contains($0.subject) })
        check("accounts: unread counts and badge", await badge(), "\(model.sessions.map { model.unread(in: $0) }) badge=\(NSApp.dockTile.badgeLabel ?? "-")")
        logAccountMenu()
        await openAccountMenu(of: model.sessions.map(\.email), model: model)
        await inboxRows(model: model, first: work, second: personal)

        // What is open in a mailbox survives switching.
        work.search.clear()
        work.selectedMailboxID = inbox(work)?.id
        work.selectedMessageID = nil
        work.selectAdjacentMessage(1)
        let workMessage = work.selectedMessageID
        model.show(personal)
        if let travel = personal.sidebar.userNodes.first(where: { $0.title == "Travel" }) {
            personal.sidebar.expanded.insert(travel.id)
            personal.selectedMailboxID = travel.id
        }
        _ = await wait(seconds: 5) { !personal.messageList.rows.isEmpty }
        personal.selectAdjacentMessage(1)
        let homeMessage = personal.selectedMessageID
        personal.search.query = "Lisbon"
        let found = await wait(seconds: 5) { !personal.search.results.isEmpty && personal.search.serverState == .complete }
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "accounts-second")
        let hits = personal.search.results.map(\.id)
        model.show(work)
        try? await Task.sleep(for: .milliseconds(600))
        let untouched = !work.search.isActive && work.selectedMessageID == workMessage && workMessage != nil && work.selectedMailboxRole == .inbox
        work.search.query = "Lisbon"
        _ = await wait(seconds: 5) { work.search.serverState == .complete }
        let foreign = work.search.results.isEmpty
        work.search.clear()
        model.show(personal)
        try? await Task.sleep(for: .milliseconds(800))
        snapshotWindows(named: "accounts-back")
        check("accounts: switching keeps what was open", found && untouched && personal.search.query == "Lisbon" && personal.search.results.map(\.id) == hits
              && personal.selectedMessageID == homeMessage && homeMessage != nil && personal.selectedMailboxTitle == "Travel" && !personal.sidebar.expanded.isEmpty)
        check("accounts: search stays inside the mailbox", foreign)
        _ = await wait(seconds: 5) { !work.directory.people.isEmpty && !personal.directory.people.isEmpty }
        let workPeople = Set(work.directory.people.filter { !$0.isSelf }.map(\.address.email)), homePeople = Set(personal.directory.people.filter { !$0.isSelf }.map(\.address.email))
        check("accounts: people don't mix", !workPeople.isEmpty && homePeople.contains("helen@family.example") && workPeople.isDisjoint(with: homePeople),
              "\(workPeople.intersection(homePeople))")
        personal.search.clear()

        // Settings of one mailbox.
        personal.settings.set(["someone@debug.example"], for: .remoteImageSenders)
        check("accounts: settings don't mix", !work.settings.strings(.remoteImageSenders).contains("someone@debug.example"))

        // Keys go to the mailbox on the screen. A key press reaches the app only while its window is key.
        personal.selectedMailboxID = inbox(personal)?.id
        _ = await wait(seconds: 5) { !personal.messageList.rows.isEmpty }
        personal.selectedMessageID = nil
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.isMailWindow }) {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(nil)
            if await wait(seconds: 3, { window.isKeyWindow }) {
                let before = work.selectedMessageID
                if let event = key(38, "j", in: window) { NSApp.postEvent(event, atStart: false) }
                let moved = await wait(seconds: 3) { personal.selectedMessageID != nil }
                check("accounts: keys act on the mailbox on the screen", moved && work.selectedMessageID == before)
            } else {
                log("accounts: message keys not checked, the window is not key")
            }
            // Straight to the menu bar: this does not depend on the window.
            if let event = key(18, "1", .command, in: window) { _ = NSApp.mainMenu?.performKeyEquivalent(with: event) }
            let first = await wait(seconds: 3) { model.session === work }
            if let event = key(19, "2", .command, in: window) { _ = NSApp.mainMenu?.performKeyEquivalent(with: event) }
            let second = await wait(seconds: 3) { model.session === personal }
            check("accounts: ⌘1 and ⌘2 switch", first && second, "first=\(first) second=\(second)")
        } else {
            check("accounts: main window is recognized", false, "\(NSApp.windows.map { $0.identifier?.rawValue ?? "-" })")
        }
        model.show(personal)

        // New mail in a mailbox that is not on the screen.
        let selected = personal.selectedMessageID
        func receive(_ subject: String) async -> MailNotification? {
            _ = try? await workServer.deliver(from: EmailAddress(email: "desk@debug.example"), subject: subject, text: "Background", date: Date())
            _ = await wait(seconds: 20) { center.posted.contains { $0.subtitle == subject } }
            return center.posted.last { $0.subtitle == subject }
        }
        let arrived = await receive("Background one")
        check("accounts: background mail is announced", arrived?.target.account == work.accountID && arrived?.body.hasPrefix("\(work.email)\n") == true
              && model.session === personal && personal.selectedMessageID == selected, arrived?.body ?? "-")
        try? await work.engine.refresh()
        check("accounts: background mail is counted", await badge())
        if let arrived {
            model.respond(to: NotificationResponse(target: arrived.target, action: nil))
            let opened = await wait(seconds: 5) { model.session === work && work.reader.currentRow?.subject == "Background one" }
            check("accounts: a click switches to the mailbox", opened && personal.selectedMessageID == selected)
        }
        // An action without opening the app leaves the user where they are, and nothing else gets marked read.
        model.show(personal)
        if let target = center.posted.last(where: { $0.subtitle == "Background one" })?.target, case let .message(_, id) = target {
            let unread = Set(work.messageList.rows.filter { !$0.isRead }.map(\.id))
            model.respond(to: NotificationResponse(target: target, action: .archive))
            let gone = await wait(seconds: 5) { work.messageList.row(for: id) == nil }
            let lost = unread.subtracting([id]).subtracting(work.messageList.rows.filter { !$0.isRead }.map(\.id))
            check("accounts: archiving in the background", gone && model.session === personal && work.selectedMessageID == nil && lost.isEmpty,
                  "gone=\(gone) selected=\(work.selectedMessageID != nil) read=\(lost.count)")
        }

        // A message belongs to the mailbox it was started in.
        model.show(work)
        work.compose()
        _ = await wait(seconds: 5) { work.composers.debugControllers.first?.model.editor.isReady == true }
        if let composer = work.composers.debugControllers.first {
            composer.model.to = [EmailAddress(email: "ann@example.com")]
            composer.model.subject = "From work"
            await composer.model.editor.insert("<p>Hello</p>")
            model.show(personal)
            try? await Task.sleep(for: .milliseconds(500))
            let stays = composer.window.isVisible && composer.model.from.text == work.email && personal.composers.isEmpty
            snapshotWindows(named: "accounts-compose")
            composer.send()
            let toast = await wait(seconds: 5) { work.toast != nil }
            try? await Task.sleep(for: .milliseconds(500))
            snapshotWindows(named: "accounts-undo")
            await work.finishOutgoing(timeout: .seconds(10))
            let sent = await workServer.headersByMailbox().values.joined().first { $0.subject == "From work" }
            let elsewhere = await homeServer.headersByMailbox().values.joined().contains { $0.subject == "From work" }
            check("accounts: a message goes from its own mailbox", stays && toast && sent?.from.first?.email == work.email && !elsewhere && model.session === personal,
                  "stays=\(stays) toast=\(toast) from=\(sent?.from.first?.email ?? "-")")
        } else { check("accounts: compose", false) }

        // HubSpot is in the work mailbox only.
        _ = await wait(seconds: 3) { work.hubspot?.status != nil && personal.hubspot?.status != nil }
        let only = work.hubspot?.isOffered == true && personal.hubspot?.isOffered == false && personal.hubspot?.canConnect == true
        model.show(personal)
        try? await Task.sleep(for: .milliseconds(500))
        personal.hubspot?.connectFromMenu()
        try? await Task.sleep(for: .milliseconds(300))
        snapshotWindows(named: "accounts-hubspot-connecting")
        let connected = await wait(seconds: 5) { personal.hubspot?.status?.isReady == true && personal.hubspot?.isConnecting == false }
        await personal.hubspot?.disconnect()
        check("accounts: HubSpot belongs to a mailbox", only && connected && personal.hubspot?.isOffered == false && work.hubspot?.isOffered == true, "only=\(only) connected=\(connected)")

        // The server stops letting the mailbox in.
        personal.selectedMailboxID = inbox(personal)?.id
        _ = await wait(seconds: 5) { !personal.messageList.rows.isEmpty }
        personal.selectAdjacentMessage(1)
        let open = personal.selectedMessageID
        personal.compose()
        _ = await wait(seconds: 5) { personal.composers.debugControllers.first?.model.editor.isReady == true }
        personal.composers.debugControllers.first?.model.subject = "Unfinished"
        await homeServer.setPersistentFailure(.authenticationRequired)
        personal.refresh()
        let expired = await wait(seconds: 10) { personal.needsSignIn }
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "accounts-expired")
        // Its row keeps the warning while another mailbox is on the screen.
        model.show(work)
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "sidebar-needs-sign-in")
        model.show(personal)
        check("accounts: an expired mailbox stays", expired && model.sessions.count == 2 && model.session === personal && !personal.messageList.rows.isEmpty && !work.needsSignIn)
        await homeServer.clearFailures()
        await connector.signOut(email: homeEmail)
        model.signInAgain(to: personal)
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "accounts-sign-in-again")
        // Usually a new session. The old one stays if it got through to the server again before the sign-in was over.
        let back = await wait(seconds: 10) {
            !model.isAddingAccount && home().map { !$0.needsSignIn && $0.status.connection == .online } ?? false
        }
        let reopened = await wait(seconds: 5) { home()?.composers.debugControllers.first?.model.subject == "Unfinished" }
        guard let renewed = home() else { return check("accounts: signed in again", false) }
        check("accounts: signed in again, everything is in place", back && reopened && model.sessions.count == 2 && model.session === renewed
              && renewed.accountID == personal.accountID && renewed.selectedMessageID == open,
              "back=\(back) draft=\(reopened) sameSession=\(renewed === personal) needsSignIn=\(renewed.needsSignIn) \(renewed.status.connection)")
        await renewed.composers.debugControllers.first?.model.discard()

        // Signing out of one.
        _ = try? await homeServer.deliver(from: EmailAddress(email: "desk@debug.example"), subject: "Home notice", text: "Hi", date: Date())
        _ = await wait(seconds: 20) { center.visible.contains { $0.target.account == renewed.accountID } }
        _ = await receive("Work notice")
        _ = await wait(seconds: 10) { renewed.localDrafts.isEmpty }
        let noticed = Set(center.visible.map(\.target.account)) == [work.accountID, renewed.accountID]
        await model.signOut(of: renewed)
        let left = (try? await work.store.accounts().fetch().map(\.email)) ?? []
        check("accounts: signing out of one", noticed && model.sessions.count == 1 && model.session === work && left == [work.email]
              && !center.visible.isEmpty && center.visible.allSatisfy { $0.target.account == work.accountID } && renewed.settings.strings(.remoteImageSenders).isEmpty,
              "noticed=\(noticed) left=\(left) visible=\(center.visible.count)")
        let later = await receive("Still here")
        check("accounts: the other one goes on", later != nil && later?.body.contains(work.email) == false && work.messageList.rows.contains { $0.subject == "Still here" })
        check("accounts: badge after signing out", await badge())
        addDemoMailbox(model)
        let again = await wait(seconds: 10) { home()?.messageList.rows.isEmpty == false && home()?.status.lastSyncedAt != nil }
        check("accounts: the same address is added again", again && model.session === home() && home()?.settings.strings(.remoteImageSenders).isEmpty == true,
              "opened=\(again) shown=\(model.session === home()) senders=\(home()?.settings.strings(.remoteImageSenders) ?? [])")
        try? await Task.sleep(for: .milliseconds(500))
        NSApp.appearance = NSAppearance(named: .darkAqua)
        try? await Task.sleep(for: .seconds(1))
        snapshotWindows(named: "accounts-dark")
        NSApp.appearance = NSAppearance(named: .aqua)
        if let demo = model.environment.fakePasswordConnector { await passwordMailbox(model: model, work: work, connector: demo) }
    }

    /// The mailbox that opens in the "browser", without the list of providers.
    private static func addDemoMailbox(_ model: AppModel) {
        model.addAccount()
        model.signIn.choose(model.signIn.providers[0])
    }

    private static var mainWindow: NSWindow? { NSApp.windows.first { $0.isVisible && $0.isMailWindow } }

    /// A mailbox with a password: the list of providers, the form and everything it can answer, signing in again, one
    /// address in two mailboxes.
    private static func passwordMailbox(model: AppModel, work: MailSession, connector: DemoPasswordConnector) async {
        let signIn = model.signIn, count = model.sessions.count
        func session() -> MailSession? { model.sessions.first { $0.kind == connector.kind } }
        func settled() async -> Bool { await wait(seconds: 5) { signIn.form?.isSettled == true } }
        func shoot(_ name: String) async {
            try? await Task.sleep(for: .milliseconds(400))
            snapshotWindows(named: "password-\(name)")
        }
        func submit(_ form: PasswordSignInForm) async {
            signIn.run { try await form.signIn() }
            _ = await wait(seconds: 5) { !signIn.isWorking }
        }

        model.addAccount()
        let offered = signIn.provider == nil && signIn.providers.count == 2 && model.isAddingAccount
        await shoot("providers")
        signIn.choose(signIn.providers[1])
        check("password: the list of providers, then the form", offered && signIn.form != nil && !signIn.isWorking)
        guard let form = signIn.form else { return }
        await shoot("empty")

        form.email = "alex"
        form.emailEntered()
        let patient = form.emailProblem == nil
        form.proceed()
        check("password: an unfinished address", patient && form.emailProblem != nil && form.lookup == .idle)
        await shoot("bad-address")

        form.email = "alex@\(DemoPasswordConnector.unknownDomain)"
        form.emailEntered()
        let searching = form.lookup == .searching
        await shoot("searching")
        let missing = await settled()
        check("password: unknown servers are asked for", searching && missing && form.lookup == .notFound && form.showsServers && !form.canSignIn)
        await shoot("manual")
        form.servers.imapHost = "imap.typed.example"
        form.email = "alexander@\(DemoPasswordConnector.unknownDomain)"
        form.emailEntered()
        check("password: typed servers survive a corrected name", form.isSettled && form.servers.imapHost == "imap.typed.example")

        form.password = "secret"
        form.email = "alex@outlook.com"
        form.emailEntered()
        let refused = await settled()
        check("password: a provider without passwords", refused && !form.acceptsPasswords && form.password.isEmpty && !form.canSignIn)
        await shoot("refused")

        form.email = "alex@icloud.com"
        form.emailEntered()
        let known = await settled()
        await shoot("app-password")
        let hinted = form.hint?.appPasswordURL != nil && signIn.helpLink == nil
        form.password = "usual password"
        await submit(form)
        check("password: an app password is needed", known && hinted && signIn.helpLink != nil && signIn.error?.contains("app password") == true)
        await shoot("app-password-error")

        // The rest goes through the fields themselves.
        form.password = ""
        let sheet = mainWindow?.attachedSheet
        func type(_ text: String, into field: NSTextField?) async {
            guard let field, let sheet else { return }
            sheet.makeFirstResponder(field)
            guard let editor = field.currentEditor() as? NSTextView else { return }
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            try? await Task.sleep(for: .milliseconds(150))
        }
        func pressReturn(in field: NSTextField?) { (field?.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        func emailField() -> NSTextField? { searchField(in: sheet?.contentView ?? NSView()) }
        func passwordField() -> NSSecureTextField? { find(NSSecureTextField.self, in: sheet?.contentView) }

        await type(DemoPasswordConnector.email, into: emailField())
        pressReturn(in: emailField())
        let found = await settled()
        check("password: another address clears the error", signIn.error == nil && signIn.helpLink == nil)
        check("password: the servers are found", found && form.email == DemoPasswordConnector.email && form.lookup == .found
              && form.summary == "imap.studio.example · smtp.studio.example" && !form.showsServers && form.hint == nil, "\(form.email) \(form.summary)")
        await type(DemoPasswordConnector.wrongPassword, into: passwordField())
        await shoot("found")
        pressReturn(in: passwordField())
        let started = await wait(seconds: 2) { signIn.isWorking }
        await shoot("checking")
        let rejected = await wait(seconds: 5) { signIn.error != nil && !signIn.isWorking }
        check("password: a wrong password", started && rejected && signIn.form === form && signIn.helpLink == nil && model.sessions.count == count
              && signIn.error?.contains("password") == true, signIn.error ?? "-")
        await shoot("wrong")
        form.showsServers = true
        form.servers.username = "alex-m"
        await shoot("servers")
        form.showsServers = false

        form.password = "right"
        signIn.run { try await form.signIn() }
        try? await Task.sleep(for: .milliseconds(300))
        signIn.stop()
        try? await Task.sleep(for: .milliseconds(1200))
        check("password: stopping keeps the form", model.sessions.count == count && model.isAddingAccount && form.password == "right" && signIn.form === form)
        await type("right", into: passwordField())
        pressReturn(in: passwordField())
        let added = await wait(seconds: 8) { session()?.messageList.rows.isEmpty == false }
        check("password: the mailbox opens with folders", added && model.session === session() && !model.isAddingAccount && signIn.form == nil
              && session()?.capabilities.containerKind == .folders && session()?.email == DemoPasswordConnector.email)
        guard let opened = session() else { return }
        await shoot("mailbox")

        await unconfirmed(model: model, session: opened, other: work, fake: connector.backend)

        // The server stops accepting the password.
        model.show(opened)
        await connector.backend.setPersistentFailure(.authenticationRequired)
        opened.refresh()
        let expired = await wait(seconds: 10) { opened.needsSignIn }
        await connector.backend.clearFailures()
        model.signInAgain(to: opened)
        let ready = await settled()
        let filled = signIn.form?.email == opened.email && signIn.form?.servers.username == "alex-m" && signIn.form?.password.isEmpty == true
        await shoot("again")
        if let form = signIn.form {
            form.password = "new"
            await submit(form)
        }
        let back = await wait(seconds: 10) { session().map { !$0.needsSignIn && $0.status.connection == .online } ?? false }
        check("password: signing in again", expired && ready && filled && back && !model.isAddingAccount && model.sessions.count == count + 1,
              "expired=\(expired) ready=\(ready) filled=\(filled) back=\(back)")

        // An attempt that succeeds after another one has started leaves nothing behind.
        final class Discarded { var emails: [String] = [] }
        let discarded = Discarded(), discard = signIn.discard
        signIn.discard = { discarded.emails.append($0.email) }
        func account(_ email: String) -> ConnectedAccount { ConnectedAccount(kind: connector.kind, email: email, backend: connector.backend) }
        model.addAccount()
        // Ignores cancelling, like a server that has already answered.
        signIn.run { await Task { try? await Task.sleep(for: .milliseconds(200)) }.value; return account("late@debug.example") }
        signIn.run { try await Task.sleep(for: .milliseconds(600)); throw BackendError.offline }
        try? await Task.sleep(for: .milliseconds(400))
        let waits = discarded.emails.isEmpty && signIn.isWorking
        let cleaned = await wait(seconds: 3) { discarded.emails == ["late@debug.example"] }
        signIn.run { throw CancellationError() }
        let quiet = await wait(seconds: 3) { !signIn.isWorking } && signIn.error == nil
        model.cancelAddingAccount()
        signIn.discard = discard
        check("password: a superseded sign-in is cleaned up", waits && cleaned && quiet, "waits=\(waits) cleaned=\(cleaned) quiet=\(quiet)")

        // The same address in two mailboxes: HubSpot is connected by address.
        if let session = session() { await model.signOut(of: session) }
        model.addAccount()
        signIn.choose(signIn.providers[1])
        if let form = signIn.form {
            form.email = work.email
            form.emailEntered()
            _ = await settled()
            form.password = "right"
            await submit(form)
        }
        let twin = session()
        let shared = await wait(seconds: 5) { twin?.hubspot?.status?.isReady == true }
        twin?.compose()
        _ = await wait(seconds: 5) { twin?.composers.debugControllers.first?.model.editor.isReady == true }
        await shoot("same-address")
        let told = twin?.name.text == "\(work.email) (IMAP)" && work.name.text == "\(work.email) (Demo)"
            && twin?.composers.debugControllers.first?.model.from.text == twin?.name.text
        await twin?.composers.debugControllers.first?.model.discard()
        if let twin { await model.signOut(of: twin) }
        check("password: mailboxes with one address are told apart", told && work.name.text == work.email, "\(twin?.name.text ?? "-"), \(work.name.text)")
        check("password: signing out leaves HubSpot to the other mailbox with this address", twin?.email == work.email && twin?.accountID != work.accountID && shared
              && twin?.hubspot?.status?.isReady == true && work.hubspot?.isOffered == true && model.sessions.count == count, "shared=\(shared)")
        model.show(work)
    }

    /// Messages that may or may not have been sent: a backend that cannot tell lost the connection.
    private static func unconfirmed(model: AppModel, session: MailSession, other: MailSession, fake: FakeBackend) async {
        await fake.setSavesSentCopies(false)
        func item(_ id: DraftID?) -> DraftItem? { session.localDrafts.first { $0.id == id } }
        func send(_ subject: String, html: String = "<p>Hello</p>", failing error: BackendError, _ phase: FakeFailurePhase) async -> DraftID? {
            await fake.injectFailure(error, for: .send, count: 1, phase: phase)
            guard let id = try? await session.engine.createDraft(DraftContent(to: [EmailAddress(email: "ruth@adler-print.example")], subject: subject, html: html))
            else { return nil }
            _ = try? await session.engine.send(id)
            // Don't sit out the undo time.
            try? await session.engine.flushDrafts()
            _ = await wait(seconds: 60) { if case .failed = item(id)?.state { true } else { false } }
            return id
        }
        func lose(_ subject: String, html: String = "<p>Hello</p>") async -> DraftID? { await send(subject, html: html, failing: .server(status: 0, message: "lost"), .afterEffect) }
        func accepted() async -> Int { await fake.acceptedMessages().count }
        /// Answers the question shown over the window.
        func answer(_ title: String, in window: NSWindow?) async -> Bool {
            guard await wait(seconds: 3, { window?.attachedSheet != nil }) else { return false }
            try? await Task.sleep(for: .milliseconds(400))
            func button(_ view: NSView?) -> NSButton? {
                guard let view else { return nil }
                if let button = view as? NSButton, button.title == title { return button }
                return view.subviews.lazy.compactMap { button($0) }.first
            }
            guard let found = button(window?.attachedSheet?.contentView) else { return false }
            found.performClick(nil)
            return await wait(seconds: 3) { window?.attachedSheet == nil }
        }

        model.show(session)
        let before = await accepted()
        // Ends with a list, as a draft from another program can: the editor adds a paragraph after it.
        guard let id = await lose("Poster order", html: "<p>Hello</p><ul><li>One</li></ul>") else { return check("unsure: draft", false) }
        let once = await accepted() == before + 1
        check("unsure: the message waits for a decision", once && item(id)?.mayHaveBeenSent == true && session.visibleLocalDrafts.map(\.id) == [id]
              && other.visibleLocalDrafts.isEmpty)
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "unsure")
        let refused = await send("Refused order", failing: .server(status: 400, message: "The address was refused."), .beforeEffect)
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "unsure-and-failed")
        check("unsure: an ordinary failure is not mixed up", item(refused).map { !$0.mayHaveBeenSent } ?? false)
        if let refused { session.discardLocalDraft(refused) }
        _ = await wait(seconds: 5) { item(refused) == nil }

        // The narrowest list.
        let narrow = NSWindow(contentViewController: NSHostingController(rootView: LocalDraftsStrip(session: session)
            .frame(width: Theme.Layout.listWidth.lowerBound)))
        narrow.isReleasedWhenClosed = false
        narrow.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "unsure-narrow")
        // Otherwise it would ask the questions below too.
        narrow.contentViewController = nil
        narrow.close()

        // Cancelling changes nothing; sending again can be undone; the compose window asks the same.
        session.draftQuestion = .sendAgain(id)
        _ = await wait(seconds: 3) { mainWindow?.attachedSheet != nil }
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "unsure-question")
        let cancelled = await answer("Cancel", in: mainWindow)
        check("unsure: cancelling the question", cancelled && item(id)?.mayHaveBeenSent == true && session.toast == nil)
        session.draftQuestion = .sendAgain(id)
        let agreed = await answer("Send Again", in: mainWindow)
        let queued = await wait(seconds: 5) { session.toast == .queued(id) }
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "unsure-queued")
        session.undoSend(id)
        func composer() -> ComposeWindowController? { session.composers.debugControllers.first { $0.model.id == id } }
        let reopened = await wait(seconds: 5) { composer()?.model.editor.isReady == true }
        let untouched = await accepted() == before + 1
        check("unsure: sending again can be undone", agreed && queued && reopened && untouched && composer()?.model.mayHaveBeenSent == true,
              "agreed=\(agreed) queued=\(queued) reopened=\(reopened)")
        let window = composer()?.window
        composer()?.send()
        _ = await wait(seconds: 3) { window?.attachedSheet != nil }
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "unsure-compose")
        let asked = await answer("Send Again", in: window)
        _ = await wait(seconds: 5) { session.toast == .queued(id) }
        try? await session.engine.flushDrafts()
        let gone = await wait(seconds: 10) { item(id) == nil }
        let twice = await accepted() == before + 2
        let sent = await fake.acceptedMessages().suffix(2)
        check("unsure: looking at the message in the editor is not an edit", twice && sent.first == sent.last)
        check("unsure: the compose window asks too", asked && gone && twice && session.composers.isEmpty, "asked=\(asked) gone=\(gone) twice=\(twice)")

        let arrived = await lose("Arrived order")
        guard let arrived else { return check("unsure: marked as sent", false) }
        await fake.injectFailure(.server(status: 400, message: "The mailbox is full."), for: .saveSentCopy)
        // Long enough for a snapshot.
        await fake.setDelay(.seconds(1))
        session.markAsSent(arrived)
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "unsure-saving")
        let busy = session.savingToSent == [arrived]
        let failed = await wait(seconds: 5) { session.savingProblems[arrived]?.contains("full") == true && session.savingToSent.isEmpty }
        try? await Task.sleep(for: .milliseconds(300))
        snapshotWindows(named: "unsure-saving-failed")
        check("unsure: the message stays if its copy can't be saved", busy && failed && item(arrived)?.mayHaveBeenSent == true, "busy=\(busy) failed=\(failed)")
        session.markAsSent(arrived)
        let marked = await wait(seconds: 5) { item(arrived) == nil && session.savingToSent.isEmpty }
        let afterMark = await accepted() == before + 3
        await fake.setDelay(.milliseconds(150))
        let sentID = await fake.mailboxID(for: .sent), last = await fake.acceptedMessages().last
        let copies = if let sentID { await fake.headers(in: sentID).filter { $0.subject == "Arrived order" } } else { [RemoteHeader]() }
        let saved = if let copy = copies.first { try? await fake.fetchRaw(copy.id) } else { Data?.none }
        check("unsure: marked as sent, the copy is in Sent", marked && afterMark && copies.count == 1 && saved == last && session.savingProblems.isEmpty,
              "marked=\(marked) copies=\(copies.count)")

        // Sent, but the server does not take the copy: signing out would lose it.
        await fake.setPersistentFailure(.server(status: 400, message: "The mailbox is full."), for: [.saveSentCopy])
        let store = session.store, account = session.accountID
        if let quiet = try? await session.engine.createDraft(DraftContent(to: [EmailAddress(email: "ruth@adler-print.example")], subject: "Quiet order", html: "<p>Hello</p>")) {
            _ = try? await session.engine.send(quiet)
            try? await session.engine.flushDrafts()
        }
        let pending = (try? await store.pendingSentCopyCount(of: account).fetch()) ?? 0
        let warning = SignOutWarning(mailbox: session.email, unsent: 0, copies: pending)
        await fake.clearFailures()
        try? await session.engine.refresh()
        var left = pending
        for _ in 0..<60 where left > 0 {
            try? await Task.sleep(for: .milliseconds(500))
            left = (try? await store.pendingSentCopyCount(of: account).fetch()) ?? left
        }
        check("unsure: a waiting copy is known before signing out", pending == 1 && warning?.title.contains("Sent folder") == true && left == 0
              && SignOutWarning(mailbox: session.email, unsent: 0, copies: 0) == nil, "pending=\(pending) left=\(left)")

        let dropped = await lose("Dropped order")
        if let dropped { session.draftQuestion = .discard(dropped) }
        _ = await wait(seconds: 3) { mainWindow?.attachedSheet != nil }
        snapshotWindows(named: "unsure-discard")
        let confirmed = await answer("Discard", in: mainWindow)
        let discarded = await wait(seconds: 5) { item(dropped) == nil }
        let afterDiscard = await accepted() == before + 5
        check("unsure: discarded", dropped != nil && confirmed && discarded && afterDiscard && other.localDrafts.isEmpty, "confirmed=\(confirmed)")
        await fake.setSavesSentCopies(true)
    }

    /// The Inbox of every mailbox in the sidebar: real clicks on the rows and the header.
    private static func inboxRows(model: AppModel, first: MailSession, second: MailSession) async {
        guard let window = mainWindow else { return check("sidebar: main window", false) }
        // Under the traffic lights and the account.
        let header = 126.0, rows = [157.0, 188.0]
        func click(_ depth: Double) async {
            let point = NSPoint(x: 100, y: window.frame.height - depth)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                     pressure: type == .leftMouseDown ? 1 : 0) else { return }
                NSApp.postEvent(event, atStart: false)
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
        model.show(first)
        second.selectedMailboxID = second.sidebar.roleNodes.first { $0.role == .sent }?.id
        second.search.query = "Lisbon"
        try? await Task.sleep(for: .milliseconds(400))
        await click(rows[1])
        let switched = await wait(seconds: 3) { model.session === second && second.selectedMailboxRole == .inbox && !second.search.isActive }
        _ = await wait(seconds: 5) { !second.messageList.rows.isEmpty }
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "sidebar-second-inbox")
        second.selectedMailboxID = second.sidebar.roleNodes.first { $0.role == .archive || $0.role == .sent }?.id
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "sidebar-other-folder")
        // From another folder of the same mailbox, then to the other mailbox.
        await click(rows[1])
        let returned = await wait(seconds: 3) { second.selectedMailboxRole == .inbox }
        await click(rows[0])
        let back = await wait(seconds: 3) { model.session === first && first.selectedMailboxRole == .inbox }
        check("sidebar: a click shows the Inbox of a mailbox", switched && returned && back, "switched=\(switched) returned=\(returned) back=\(back)")

        await click(header)
        let folded = await wait(seconds: 3) { model.isInboxSectionCollapsed }
        let remembered = model.environment.settings.bool(forKey: "sidebar.inboxCollapsed")
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "sidebar-collapsed")
        await click(header)
        let unfolded = await wait(seconds: 3) { !model.isInboxSectionCollapsed }
        check("sidebar: the Inbox section folds and is remembered", folded && remembered && unfolded, "folded=\(folded) unfolded=\(unfolded)")
        model.isInboxSectionCollapsed = false
    }

    /// Clicks the account at the top of the sidebar and takes a snapshot of its menu: a popover of the app's own.
    private static func openAccountMenu(of emails: [String], model: AppModel) async {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.isMailWindow }) else { return }
        let point = NSPoint(x: 90, y: window.frame.height - 60)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { return }
            NSApp.postEvent(event, atStart: false)
            try? await Task.sleep(for: .milliseconds(60))
        }
        func popover() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.className.contains("Popover") } }
        let isOpen = await wait(seconds: 3) { popover() != nil }
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "accounts-menu")
        // Escape closes it.
        popover()?.cancelOperation(nil)
        let isClosed = await wait(seconds: 3) { popover() == nil }
        let titles = AccountPopover.groups(model: model).joined().map(\.title)
        check("accounts: the account menu opens and closes", isOpen && isClosed, "open=\(isOpen) closed=\(isClosed)")
        check("accounts: the account menu has actions, not mailboxes", titles.contains("Add Account…") && !titles.contains { emails.contains($0) }, titles.joined(separator: " | "))
    }

    /// What the "Account" menu holds: it cannot be seen in a window snapshot.
    private static func logAccountMenu() {
        guard let menu = NSApp.mainMenu?.items.first(where: { $0.title == "Account" })?.submenu else { return check("accounts: menu", false) }
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        log("account menu: " + menu.items.map { item in
            item.isSeparatorItem ? "—" : (item.state == .on ? "✓ " : "") + item.title
                + (item.badge.map { " (\($0.stringValue ?? ""))" } ?? "") + (item.keyEquivalent.isEmpty ? "" : " ⌘\(item.keyEquivalent)")
        }.joined(separator: " | "))
    }

    private static func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: code)
    }

    private static func find<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        if let found = view as? V { return found }
        return view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// `-debug-live-send`: REAL sending of three messages from the open mailbox to its own address: an ordinary
    /// one, a reply, 20 MB. Run only with the consent of the mailbox owner. Addresses and texts are not written
    /// to the log.
    private static func liveSend(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 20, { model.session != nil }), let session = model.session else { return log("FAIL no session\nDONE") }
        let engine = session.engine, store = session.store, own = EmailAddress(email: session.email)
        let stamp = Int(Date().timeIntervalSince1970)
        let online = await wait(seconds: 40) { session.status.lastSyncedAt != nil }
        check("mailbox synced", online)
        guard online else { return log("DONE") }

        /// Finds the message in the database, where synchronization with the server brought it.
        func arrived(_ subject: String, in role: MailboxRole, seconds: Double) async -> MessageRow? {
            guard let box = try? await store.mailbox(of: session.accountID, role: role).fetch() else { return nil }
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                if let row = try? await store.messages(in: box.id, limit: 50).fetch().first(where: { $0.subject == subject }) { return row }
                try? await engine.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
            return nil
        }
        func send(_ id: DraftID, subject: String) async -> MessageRow? {
            do {
                guard let draft = try await store.draft(id).fetch(), !draft.content.recipients.isEmpty,
                      draft.content.recipients.allSatisfy({ $0.email.lowercased() == own.email.lowercased() }) else {
                    check("recipient is the owner", false)
                    try? await engine.discardDraft(id)
                    return nil
                }
                let started = ContinuousClock.now
                try await engine.send(id)
                let gone = await wait(seconds: 90) { !session.localDrafts.contains { $0.id == id } }
                let state = (try? await store.draft(id).fetch())?.map { "\($0.state)" } ?? "sent"
                let row = await arrived(subject, in: .inbox, seconds: 60)
                let copies = await arrived(subject, in: .sent, seconds: 20)
                check("message \(subject.hasPrefix("Re:") ? "reply" : "new")", gone && row != nil && copies != nil,
                      "state=\(state) inbox=\(row != nil) sent=\(copies != nil) after \(ContinuousClock.now - started)")
                return row
            } catch {
                check("send", false, ErrorText.describe(error))
                return nil
            }
        }
        do {
            let subject = "ZestMail test \(stamp) — проверка"
            let first = try await engine.createDraft(DraftContent(to: [own], subject: subject,
                html: "<p>Привет! Это <b>тестовое письмо</b> из ZestMail.</p><ul><li>раз</li><li>два</li></ul>"))
            guard let row = await send(first, subject: subject) else { return log("DONE") }

            let reply = try await engine.createDraft(.reply, to: row.id)
            if var content = try await store.draft(reply).fetch()?.content {
                content.html = "<p>Тестовый ответ из ZestMail.</p>"
                try await engine.saveDraft(reply, content)
            }
            if let answer = await send(reply, subject: "Re: \(subject)") {
                try? await engine.loadBody(answer.id)
                let original = try await store.message(row.id).fetch(), detail = try await store.message(answer.id).fetch()
                check("reply is in the same thread", answer.threadID != nil && answer.threadID == row.threadID)
                check("reply headers", detail?.inReplyTo != nil && detail?.inReplyTo == original?.rfcMessageID)
                check("sender name", answer.from.first?.name?.isEmpty == false)
            }

            let bigSubject = "ZestMail test \(stamp) — 20 MB"
            let file = outputFolder.appendingPathComponent("Тест 20 МБ.bin")
            let bytes = Data((0..<20 * 1_048_576).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 13) })
            try bytes.write(to: file)
            let big = try await engine.createDraft(DraftContent(to: [own], subject: bigSubject, html: "<p>Вложение 20 МБ.</p>"))
            try await engine.attach([file], to: big) { _ in "application/octet-stream" }
            if let received = await send(big, subject: bigSubject) {
                try? await engine.loadBody(received.id)
                let part = try await store.message(received.id).fetch()?.body?.attachments.first
                let same = part.flatMap { try? Data(contentsOf: $0.fileURL) } == bytes
                check("20 MB attachment is intact", same && part?.filename == "Тест 20 МБ.bin", "size=\(part?.size ?? 0)")
            }
            try? FileManager.default.removeItem(at: file)
        } catch {
            check("live send", false, ErrorText.describe(error))
        }
        log("DONE")
    }

    /// Smart Inbox: sections, manual importance, VIP, collapsing, mode.
    private static func smartInbox(session: MailSession, fake: FakeBackend) async {
        let list = session.messageList, stranger = EmailAddress(name: "Debug Stranger", email: "stranger@debug.example")
        session.selectedMailboxID = session.sidebar.roleNodes.first { $0.role == .inbox }?.id
        _ = try? await fake.deliver(from: stranger, subject: "Debug stranger")
        func section() -> ListSection.Kind? {
            list.sections.first { $0.rows.contains { $0.subject == "Debug stranger" } }?.kind
        }
        check("smart: stranger is new", await wait(seconds: 20) { section() == .new },
              "sections=\(list.sections.map { "\($0.kind):\($0.rows.count)" })")
        guard let row = list.rows.first(where: { $0.subject == "Debug stranger" }) else { return }

        list.toggleCollapsed(.important)
        let hidden = list.sections.first { $0.kind == .important }.map { section in
            section.isCollapsed == true && section.rows.allSatisfy { !session.displayOrder.contains($0.id) } } ?? false
        check("smart: collapsed section is skipped", hidden && !list.loadsMoreByItself)
        session.setImportant(row.id, true)
        let marked = await wait(seconds: 3) { section() == .important }
        check("smart: mark opens its section", marked && session.displayOrder.contains(row.id)
              && list.classifications[row.id]?.reason == .markedImportant)
        session.setImportant(row.id, nil)
        let automatic = await wait(seconds: 3) { section() == .new }
        session.setVIP(stranger, true)
        let vip = await wait(seconds: 3) { section() == .important && list.classifications[row.id]?.reason == .vipSender }
        check("smart: automatic priority and VIP", automatic && vip, "automatic=\(automatic) vip=\(vip)")
        // An open message stays in place and moves to Seen once another is selected. Marking it by hand brings it back.
        session.selectedMessageID = row.id
        let read = await wait(seconds: 5) { list.row(for: row.id)?.isRead == true }
        let stays = section() == .important
        session.selectedMessageID = nil
        let seen = await wait(seconds: 3) { section() == .seen }
        session.setImportant(row.id, true)
        let pinned = await wait(seconds: 3) { section() == .important }
        session.setImportant(row.id, nil)
        let released = await wait(seconds: 3) { section() == .seen }
        check("smart: seen mail leaves Important", read && stays && seen && pinned && released,
              "read=\(read) stays=\(stays) seen=\(seen) pinned=\(pinned) released=\(released)")
        session.selectedMessageID = nil
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "light-smart")
        session.setInboxMode(.newest)
        let newest = await wait(seconds: 3) { !list.sections.contains { $0.kind == .important } }
        snapshotWindows(named: "light-newest")
        session.setInboxMode(.smart)
        session.setVIP(stranger, false)
        let smart = await wait(seconds: 3) { list.sections.first?.kind == .important }
        check("smart: mode switch", newest && smart)
    }

    /// The HubSpot panel against the demo HubSpot: what it shows, logging, creating a contact, the connection.
    private static func crm(session: MailSession, server: FakeHubspot) async {
        guard let hubspot = session.hubspot else { return check("crm: panel exists", false) }
        session.selectedMailboxID = session.sidebar.roleNodes.first { $0.role == .inbox }?.id
        _ = await wait(seconds: 5) { !session.messageList.rows.isEmpty }
        if !hubspot.isPanelShown { hubspot.toggle() }
        check("crm: panel fits", await wait(seconds: 3) { hubspot.isPanelShown }, "missing=\(hubspot.missingWidth)")

        func open(_ email: String) async -> Bool {
            guard let row = session.messageList.rows.first(where: { $0.from.first?.email == email && !$0.isDraft }) else { return false }
            session.selectedMessageID = row.id
            return await wait(seconds: 10) { hubspot.open?.id == row.id && hubspot.messageStatus != .loading && hubspot.person != .loading }
        }

        // The latest message from Sam was logged by a colleague.
        let sam = await open("sam@contoso.example")
        let found = hubspot.messageStatus.value?.logged
        check("crm: finds a logged message", sam && found?.emailID == "801" && found?.records.map(\.recordID) == ["502", "302"], "\(hubspot.messageStatus)")

        let priya = await open("priya@northwind.example"), person = hubspot.person.value
        check("crm: contact, company and deals", priya && person?.contact?.name == "Priya Raman" && person?.contact?.owner == "Grace Hopper"
              && person?.companies.count == 2 && person?.deals.map(\.stage) == ["Contract sent", "Closed won"], "\(hubspot.person)")
        let suggestions = hubspot.messageStatus.value?.suggestions ?? []
        check("crm: nothing is written by looking", server.writes.isEmpty && hubspot.messageStatus.value?.logged == nil
              && suggestions.map(\.recordID).starts(with: ["501", "301", "401"]), "\(suggestions.map(\.label))")
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "light-crm")

        // The picker lives in a popover, so it's shown in a window of its own here.
        let picker = NSWindow(contentViewController: NSHostingController(rootView: AssociationPicker(
            hubspot: hubspot, initial: suggestions, suggestions: suggestions, saveLabel: "Log to HubSpot", requiresRecords: true) {}))
        picker.isReleasedWhenClosed = false
        picker.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "light-crm-picker")
        picker.close()
        check("crm: search", (try? await hubspot.search("contoso"))?.map(\.id.type) == [.contacts, .contacts, .companies, .deals])

        hubspot.save(suggestions)
        let logged = await wait(seconds: 5) { hubspot.messageStatus.value?.logged != nil && hubspot.saving.isEmpty }
        let keys = Set(suggestions.map(\.id)), emailID = hubspot.messageStatus.value?.logged?.emailID ?? ""
        check("crm: message is logged", logged && server.writes == [.createEmail(id: emailID, records: keys)], "\(server.writes)")
        hubspot.save(suggestions.filter { $0.type == .contacts })
        let changed = await wait(seconds: 5) { hubspot.saving.isEmpty && hubspot.messageStatus.value?.logged?.records.allSatisfy { $0.type == .contacts } == true }
        let created = server.writes.count { if case .createEmail = $0 { true } else { false } }
        check("crm: associations change", changed && created == 1, "\(server.writes)")
        try? await Task.sleep(for: .milliseconds(300))
        snapshotWindows(named: "light-crm-logged")

        // Opened again, the message is known without a search in HubSpot.
        session.selectedMessageID = nil
        let searches = server.requests.count { $0.hasSuffix("emails/search") }
        let again = await open("priya@northwind.example")
        check("crm: logged message is remembered", again && hubspot.messageStatus.value?.logged?.emailID == emailID
              && server.requests.count { $0.hasSuffix("emails/search") } == searches)

        let zoe = await open("zoe@atelier.example"), before = server.writes.count
        let unknown = hubspot.person.value.map { $0.contact == nil } ?? false
        try? await Task.sleep(for: .milliseconds(300))
        snapshotWindows(named: "light-crm-unknown")
        if let address = hubspot.selected { hubspot.createContact(address) }
        let added = await wait(seconds: 5) { hubspot.person.value?.contact?.name == "Zoë Brontë" }
        let suggested = await wait(seconds: 5) { hubspot.messageStatus.value?.suggestions.first?.description == "zoe@atelier.example" }
        check("crm: contact is created", zoe && unknown && added && suggested
              && Array(server.writes.dropFirst(before)) == [.createContact(email: "zoe@atelier.example")], "\(server.writes.dropFirst(before))")

        server.setOffline(true)
        _ = await open("jose@lumen.example")
        let failed = if case .failed = hubspot.person { true } else { false }
        server.setOffline(false)
        hubspot.retryIfFailed()
        let recovered = await wait(seconds: 5) { hubspot.person.value != nil && hubspot.messageStatus.value != nil }
        check("crm: offline and back", failed && recovered, "failed=\(failed)")

        // A hidden panel asks HubSpot nothing.
        hubspot.toggle()
        let quiet = server.requests.count
        session.selectAdjacentMessage(1)
        try? await Task.sleep(for: .seconds(1))
        check("crm: hidden panel is quiet", !hubspot.isPanelShown && server.requests.count == quiet)
        hubspot.toggle()
        _ = await wait(seconds: 5) { hubspot.person.value != nil }

        await hubspot.disconnect()
        let gone = !hubspot.isOffered && hubspot.canConnect
        hubspot.connectFromMenu()
        try? await Task.sleep(for: .milliseconds(300))
        snapshotWindows(named: "light-crm-connect")
        let connected = await wait(seconds: 5) { hubspot.status?.isReady == true && !hubspot.isConnecting && hubspot.person.value != nil }
        check("crm: disconnect and connect", gone && connected && hubspot.isPanelShown, "gone=\(gone) connected=\(connected)")
        _ = await open("priya@northwind.example")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        try? await Task.sleep(for: .milliseconds(600))
        snapshotWindows(named: "dark-crm")
        NSApp.appearance = NSAppearance(named: .aqua)
        session.selectedMessageID = nil
    }

    /// Notifications with their buttons, the Dock badge, a closed window, the settings.
    /// A thread of five messages: the cards, the hidden quotes, the HubSpot status of each message.
    private static func conversation(session: MailSession, fake: FakeBackend) async {
        NSApp.appearance = NSAppearance(named: .aqua)
        let priya = EmailAddress(name: "Priya Raman", email: "priya@northwind.example")
        let me = EmailAddress(name: "Alex Morgan", email: session.email)
        let texts = [
            "Hi Alex,\n\nCould you send the rollout plan before Friday? The board meets on Monday.\n\nPriya",
            "Hi Priya,\n\nSure. The draft is ready, I need a day for the numbers.\n\nAlex",
            "Great. Please add the training costs too: finance asked about them twice.",
            // Long enough for the thread not to fit the window.
            "Added. Two trainers for three weeks, the rest is remote.\n\n"
                + (1...12).map { "\($0). Week \($0): two sessions on site, one remote, notes the same day." }.joined(separator: "\n\n"),
            "Thank you, this is exactly what we need. I will bring it to the board on Monday.\n\nPriya",
        ]
        let sent = await fake.mailboxID(for: .sent), start = Date().addingTimeInterval(-3 * 86_400)
        var parent: RemoteMessageID?, quote = ""
        for (index, text) in texts.enumerated() {
            // One message has a color of its own: in the dark theme it is shown on paper.
            let html = "<div\(index == 1 ? " style=\"color:#222\"" : "")>\(text.replacingOccurrences(of: "\n", with: "<br>"))</div>"
            let author = index % 2 == 0 ? priya : me
            parent = try? await fake.deliver(from: author, subject: index == 0 ? "Debug rollout" : index == 4 ? "Fw: Debug rollout" : "Re: Debug rollout", text: text,
                                             html: html + quote, date: start.addingTimeInterval(Double(index) * 40_000),
                                             isRead: index != 2, replyingTo: parent, to: index % 2 == 0 ? nil : sent)
            quote = "<br><div class=\"gmail_quote\"><div class=\"gmail_attr\">On 21 Dec 2026, \(author.name ?? "") wrote:</div>"
                + "<blockquote class=\"gmail_quote\">\(html)\(quote)</blockquote></div>"
        }
        session.selectedMailboxID = session.sidebar.roleNodes.first { $0.role == .inbox }?.id
        func rows() -> [MessageRow] { session.messageList.rows.filter { $0.subject.hasSuffix("Debug rollout") } }
        func listed() -> [MessageRow] { session.messageList.sections.flatMap(\.rows).filter { $0.subject.hasSuffix("Debug rollout") } }
        _ = await wait(seconds: 10) { rows().count == 3 }
        check("conversation: one row in the list", listed().count == 1 && listed().first?.isRead == false && listed().first?.threadMessageCount == 5,
              "rows=\(listed().count) unread=\(listed().first?.isRead == false)")
        guard let last = rows().max(by: { $0.date < $1.date }) else { return check("conversation: delivered", false) }
        session.selectedMessageID = last.id
        let conversation = session.conversation
        let whole = await wait(seconds: 10) { conversation.messages.count == 5 && session.reader.content != nil }
        check("conversation: the user's replies are among the cards", whole && conversation.earlier.count == 4 && conversation.later.isEmpty
              && conversation.messages.map { session.isOwn($0.row.from.first) } == [false, true, false, true, false],
              "messages=\(conversation.messages.count)")

        let read = await wait(seconds: 5) { rows().allSatisfy(\.isRead) }
        check("conversation: all messages are open and read", read && conversation.expanded.count == 4, "read=\(read) open=\(conversation.expanded.count)")
        func html(_ reader: ReaderModel?) -> String { reader?.content?.rendered.html ?? "" }
        func history(_ reader: ReaderModel?) -> String { reader?.content?.quote?.html ?? "" }
        let hidden = !html(session.reader).contains("training costs") && history(session.reader).contains("training costs") && !session.reader.showsQuote
        try? await Task.sleep(for: .seconds(1))
        snapshotWindows(named: "conversation-light")
        await snapshotWebView(named: "conversation")
        check("conversation: a forward in the thread hides its history too", hidden)
        // Coming back: everything is in the database.
        session.selectedMessageID = nil
        try? await Task.sleep(for: .milliseconds(300))
        let clock = ContinuousClock(), begin = clock.now
        session.selectedMessageID = last.id
        let waited = !conversation.isSettled
        while !conversation.isSettled { try? await Task.sleep(for: .milliseconds(5)) }
        let took = clock.now - begin
        check("conversation: shown at once with everything drawn", waited && took < .milliseconds(480), "\(took)")
        try? await Task.sleep(for: .milliseconds(300))
        session.reader.showsQuote = true
        try? await Task.sleep(for: .seconds(1))
        snapshotWindows(named: "conversation-history")
        session.reader.showsQuote = false

        guard whole, let hubspot = session.hubspot else { return }
        let first = conversation.messages[0].id, second = conversation.messages[1].id
        let opened = await wait(seconds: 5) { html(conversation.reader(for: first)).contains("before Friday") && html(conversation.reader(for: second)).contains("The draft is ready") }
        check("conversation: every card has its own text", opened && !html(conversation.reader(for: second)).contains("before Friday") && session.selectedMessageID == last.id)

        if !hubspot.isPanelShown { hubspot.toggle() }
        let ids = conversation.messages.map(\.id)
        let asked = await wait(seconds: 10) { ids.allSatisfy { hubspot.logState(of: $0) == .notLogged } }
        conversation.focus(first)
        let focused = await wait(seconds: 10) { hubspot.open?.id == first && hubspot.messageStatus.value?.suggestions.isEmpty == false }
        hubspot.save(hubspot.messageStatus.value?.suggestions ?? [])
        let logged = await wait(seconds: 10) { hubspot.logState(of: first) == .logged }
        check("conversation: every message has its own HubSpot status", asked && focused && logged
              && ids.dropFirst().allSatisfy { hubspot.logState(of: $0) == .notLogged },
              "asked=\(asked) focused=\(focused) states=\(ids.map { hubspot.logState(of: $0) })")
        try? await Task.sleep(for: .seconds(1))
        snapshotWindows(named: "conversation-hubspot")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        try? await Task.sleep(for: .seconds(1))
        snapshotWindows(named: "conversation-dark")
        NSApp.appearance = NSAppearance(named: .aqua)
        conversation.collapse(second)
        check("conversation: a card folds back", !conversation.expanded.contains(second) && conversation.reader(for: second) == nil)

        // From the middle of the thread the rest is below.
        session.selectedMessageID = rows().sorted { $0.date < $1.date }.dropFirst().first?.id
        check("conversation: messages below", conversation.earlier.count == 2 && conversation.later.count == 2 && conversation.expanded.count == 4)
        session.selectedMessageID = nil
        check("conversation: closed", conversation.messages.isEmpty)
        if let id = listed().first?.id { session.archive([id]) }
        check("conversation: archived as a whole", await wait(seconds: 5) { rows().isEmpty })
    }

    private static func desktop(model: AppModel, session: MailSession, fake: FakeBackend) async {
        guard let center = model.environment.notifications as? FakeNotificationCenter else { return check("desktop: demo notifications", false) }
        func inbox() -> MailboxNode? { session.sidebar.roleNodes.first { $0.role == .inbox } }
        /// The badge counts every mailbox: with `-fake-persist` there may be another one.
        func others() -> Int { model.sessions.filter { $0 !== session }.reduce(0) { $0 + model.unread(in: $1) } }
        func badgeMatches() async -> Bool {
            await wait(seconds: 5) { NSApp.dockTile.badgeLabel == DockBadge.text(unread: others() + (inbox()?.unreadCount ?? 0)) }
        }
        /// Delivers a message and waits for its notification.
        func receive(_ subject: String) async -> NotificationTarget? {
            _ = try? await fake.deliver(from: EmailAddress(email: "desk@debug.example"), subject: subject, text: "Desk", date: Date())
            _ = await wait(seconds: 20) { center.posted.contains { $0.subtitle == subject } }
            return center.posted.last { $0.subtitle == subject }?.target
        }
        func isShown(_ target: NotificationTarget) -> Bool { center.visible.contains { $0.target == target } }
        func isRead(_ target: NotificationTarget) async -> Bool? {
            guard case let .message(_, id) = target else { return nil }
            return try? await session.store.rows([id]).fetch().first?.isRead
        }

        session.selectedMailboxID = session.sidebar.roleNodes.first { $0.role == .sent }?.id
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is ComposeWindow) }) else {
            return check("desktop: main window", false)
        }
        guard let first = await receive("Desk open") else { return check("desktop: notification", false) }
        // The engine rereads the server's counters at intervals; a refresh does it now.
        try? await session.engine.refresh()
        let unread = await fake.currentMailboxes().first { $0.role == .inbox }?.unreadCount ?? -1
        let badge = await wait(seconds: 5) { NSApp.dockTile.badgeLabel == DockBadge.text(unread: others() + unread) }
        check("desktop: notification and badge", unread > 0 && badge, "server=\(unread) badge=\(NSApp.dockTile.badgeLabel ?? "-")")

        // The window is closed, the app lives on. A click brings the window back with the message open.
        window.performClose(nil)
        try? await Task.sleep(for: .seconds(1))
        let closed = !window.isVisible
        model.respond(to: NotificationResponse(target: first, action: nil))
        let reopened = await wait(seconds: 5) { NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is ComposeWindow) } }
        let opened = await wait(seconds: 5) { session.reader.currentRow?.subject == "Desk open" && session.selectedMailboxRole == .inbox }
        let withdrawn = await wait(seconds: 5) { !isShown(first) }
        let openedRead = await isRead(first)
        check("desktop: click opens the message", closed && reopened && opened && withdrawn && openedRead == true,
              "closed=\(closed) reopened=\(reopened) opened=\(opened) withdrawn=\(withdrawn) read=\(openedRead == true)")
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "light-notification")

        if let target = await receive("Desk read") {
            model.respond(to: NotificationResponse(target: target, action: .markRead))
            let gone = await wait(seconds: 5) { !isShown(target) }
            let read = await isRead(target), badge = await badgeMatches()
            check("desktop: mark as read", gone && read == true && badge)
        } else { check("desktop: mark as read", false) }

        if let target = await receive("Desk archive"), case let .message(_, id) = target {
            _ = await wait(seconds: 5) { session.messageList.row(for: id) != nil }
            let archives = await fake.appliedMutations().count { if case .archive = $0 { true } else { false } }
            model.respond(to: NotificationResponse(target: target, action: .archive))
            let gone = await wait(seconds: 5) { !isShown(target) && session.messageList.row(for: id) == nil }
            _ = await wait(seconds: 10) { session.pendingActionCount == 0 }
            let sent = await fake.appliedMutations().count { if case .archive = $0 { true } else { false } } == archives + 1
            let badge = await badgeMatches()
            check("desktop: archive", gone && sent && badge, "gone=\(gone) server=\(sent) badge=\(badge)")
        } else { check("desktop: archive", false) }

        if let target = await receive("Desk reply") {
            model.respond(to: NotificationResponse(target: target, action: .reply))
            func composer() -> ComposeWindowController? { session.composers.debugControllers.first { $0.model.subject == "Re: Desk reply" } }
            let ready = await wait(seconds: 10) { composer()?.model.editor.isReady == true }
            check("desktop: reply", ready && composer()?.model.to.first?.email == "desk@debug.example")
            composer()?.window.performClose(nil)
            _ = await wait(seconds: 5) { session.composers.isEmpty }
        } else { check("desktop: reply", false) }

        // Signed out since: the click must not touch the current mailbox.
        let selected = session.selectedMessageID
        model.respond(to: NotificationResponse(target: .message(AccountID(rawValue: -1), MessageID(rawValue: 1)), action: .archive))
        try? await Task.sleep(for: .milliseconds(200))
        check("desktop: foreign notification is ignored", session.selectedMessageID == selected && session.pendingActionCount == 0)

        // Both near the very top, where the system's own title bar may react too, and below it.
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is ComposeWindow) }) {
            for depth in [10.0, 34.0] {
                let small = window.frame
                await doubleClick(window, x: 150, depth: depth)
                let zoomed = await wait(seconds: 2) { window.frame.width > small.width + 50 }
                try? await Task.sleep(for: .milliseconds(700))
                let large = window.frame
                await doubleClick(window, x: 150, depth: depth)
                let restored = await wait(seconds: 2) { abs(window.frame.width - small.width) < 2 }
                try? await Task.sleep(for: .milliseconds(700))
                check("desktop: double click zooms at \(Int(depth)) pt", zoomed && large.width > small.width + 50 && restored,
                      "\(small.size) -> \(large.size) -> \(window.frame.size) screen=\(window.screen?.visibleFrame.size ?? .zero)")
            }
        }

        let item = model.loginItem, isOffByDefault = !item.isOn
        let settings = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(loginItem: item)))
        settings.isReleasedWhenClosed = false
        settings.orderFront(nil)
        item.setOn(true)
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "light-settings")
        let isOn = item.isOn
        item.setOn(false)
        settings.close()
        check("desktop: login item is off by default", isOffByDefault && isOn && !item.isOn)
        session.selectedMessageID = nil
    }

    /// - Parameter depth: the distance from the top of the window.
    private static func doubleClick(_ window: NSWindow, x: CGFloat, depth: CGFloat) async {
        let point = NSPoint(x: x, y: window.frame.height - depth)
        for count in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                                                     pressure: type == .leftMouseDown ? 1 : 0) else { return }
                NSApp.postEvent(event, atStart: false)
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    /// People and the filter, server search, Trash, working without a network.
    private static func searching(session: MailSession, fake: FakeBackend) async {
        let search = session.search
        // Someone there is correspondence with.
        guard let person = session.directory.people.first(where: { !$0.isSelf && $0.received > 1 && $0.name != nil })?.address,
              let first = person.name?.split(separator: " ").first.map(String.init) else { return check("people are known", false) }
        search.query = first
        let suggested = await wait(seconds: 3) { search.suggestions.contains { $0.person == person } }
        check("people are suggested", suggested, "“\(first)” of \(session.directory.people.count) people in \(search.debugSuggestionTime.map { "\($0)" } ?? "-")")
        _ = await wait(seconds: 5) { !search.results.isEmpty && search.serverState != .searching }
        try? await Task.sleep(for: .milliseconds(300))
        snapshotWindows(named: "light-people")
        search.query = "\(first) report"
        let rest = await wait(seconds: 3) { search.suggestions.first?.rest == "report" }
        check("person with other words", rest && search.person == nil)

        search.choose(PersonSuggestion(person: person))
        func isWith(_ row: MessageRow) -> Bool { (row.from + row.to).contains { $0.email == person.email } }
        let filtered = await wait(seconds: 5) { search.query.isEmpty && !search.results.isEmpty && search.serverState == .complete }
        check("person filter", filtered && search.results.allSatisfy { $0.section == .copyOnly || isWith($0.row) || $0.others.contains(where: isWith) },
              "results=\(search.results.count) server=\(search.serverState)")
        snapshotWindows(named: "light-person")
        search.setRole(.to)
        let to = await wait(seconds: 5) { search.results.allSatisfy { $0.row.to.contains { $0.email == person.email } } }
        search.setRole(.from)
        let from = await wait(seconds: 5) { !search.results.isEmpty && search.results.allSatisfy { $0.row.from.first?.email == person.email } }
        check("from and to", to && from)

        // ⌫ in an empty field. The app may be running in the background, so the key goes straight to the
        // window's handler.
        if let window = NSApp.windows.first(where: { $0.isVisible && !($0 is ComposeWindow) }),
           let field = window.contentView.flatMap({ searchField(in: $0) }),
           let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: "\u{7F}",
                                        charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51) {
            window.makeFirstResponder(field)
            let focused = await wait(seconds: 3) { search.isFieldFocused }
            let handled = session.handleKey(event, in: window)
            check("backspace removes the filter", focused && handled && !search.isActive, "focused=\(focused) handled=\(handled)")
            window.makeFirstResponder(nil)
        } else {
            check("backspace removes the filter", false, "no search field")
        }
        search.clear()

        // A message that is not on this Mac.
        var remote: RemoteHeader?
        let hidden = [await fake.mailboxID(for: .trash), await fake.mailboxID(for: .junk)].compactMap { $0 }
        for header in await fake.headersByMailbox().values.joined() where header.subject.count > 5 && !header.isDraft
            && header.mailboxes.allSatisfy({ !hidden.contains($0) }) {
            let known = (try? await session.store.match(header.subject, in: session.accountID, limit: 500).fetch()) ?? []
            if !known.contains(where: { $0.subject == header.subject && abs($0.date.timeIntervalSince(header.date)) < 1 }) { remote = header; break }
        }
        if let remote {
            search.query = remote.subject
            let found = await wait(seconds: 10) { search.results.contains { ([$0.row] + $0.others).contains { $0.subject == remote.subject && abs($0.date.timeIntervalSince(remote.date)) < 1 } } }
            check("server finds old mail", found, "results=\(search.results.count) server=\(search.serverState)")
        } else {
            log("server search: everything is already on this Mac")
        }

        // Trash: a message from it is visible only when searching in it.
        search.query = "Debug delivery"
        _ = await wait(seconds: 5) { search.serverState == .complete }
        let excluded = search.results.isEmpty
        if let trash = session.sidebar.roleNodes.first(where: { $0.role == .trash }) {
            search.setScope(.init(mailbox: trash.id, role: .trash, title: trash.title))
            let inTrash = await wait(seconds: 5) { search.results.first?.row.subject.hasPrefix("Debug delivery") == true }
            check("trash is searched only on request", excluded && inTrash, "excluded=\(excluded) inTrash=\(inTrash)")
        }
        search.clear()

        await fake.setPersistentFailure(.offline)
        search.query = "report"
        let offline = await wait(seconds: 5) { if case .failed = search.serverState { !search.results.isEmpty } else { false } }
        try? await Task.sleep(for: .milliseconds(300))
        snapshotWindows(named: "light-search-offline")
        await fake.clearFailures()
        await session.engine.networkBecameAvailable()
        let resumed = await wait(seconds: 10) { search.serverState == .complete || search.serverState == .more }
        check("search without network", offline && resumed, "offline=\(offline) resumed=\(resumed)")
        search.clear()
    }

    private static func searchField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { searchField(in: $0) }.first
    }

    /// Messages: a reply with an attachment, undoing a send, sending, a draft to the server and back, without a
    /// network.
    private static func composing(session: MailSession, fake: FakeBackend) async {
        func composer(_ subject: String) -> ComposeWindowController? {
            session.composers.debugControllers.first { $0.model.subject == subject }
        }
        func onServer(_ role: MailboxRole, _ subject: String) async -> [RemoteHeader] {
            guard let id = await fake.mailboxID(for: role) else { return [] }
            return await fake.headers(in: id).filter { $0.subject == subject }
        }
        func waitServer(_ role: MailboxRole, _ subject: String, count: Int, seconds: Double) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                if await onServer(role, subject).count == count { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return false
        }

        guard let row = session.messageList.rows.first(where: { !$0.subject.isEmpty && !$0.isDraft }) else { return }
        session.selectedMessageID = row.id
        _ = await wait(seconds: 10) { if case .loaded = session.reader.state { true } else { false } }
        session.reply(.reply)
        let subject = row.subject.lowercased().hasPrefix("re:") ? row.subject : "Re: \(row.subject)"
        let opened = await wait(seconds: 10) { composer(subject)?.model.editor.isReady == true }
        check("reply opens", opened, "to=\(composer(subject)?.model.to.count ?? -1)")
        guard let reply = composer(subject) else { return }
        await reply.model.editor.insert("<p>Привет! <b>Жирный</b> ответ.</p><ul><li>раз</li><li>два</li></ul>")
        let big = outputFolder.appendingPathComponent("Большой файл.bin")
        try? Data(count: 20 * 1_048_576).write(to: big)
        reply.model.attach([big])
        _ = await wait(seconds: 10) { reply.model.attachments.count == 1 }
        try? await Task.sleep(for: .milliseconds(800))
        snapshotWindows(named: "compose")
        await snapshotWebView(named: "compose", in: reply.window)

        // Typing goes through the DOM, a button expands the quote.
        let typed = await reply.model.editor.webView.callAsyncJavaScriptText("""
            document.querySelector('.tiptap').focus(); document.execCommand('insertText', false, 'набрано');
            document.querySelector('#quote button').click();
            await new Promise(r => setTimeout(r, 600));
            return document.querySelector('.quoted').hidden ? '' : document.querySelector('.tiptap').innerText
            """)
        let html = await reply.model.editor.currentHTML() ?? ""
        check("typing and quote", typed.contains("набрано") && html.contains("набрано"))
        await snapshotWebView(named: "compose-quote", in: reply.window)

        reply.send()
        let queued = await wait(seconds: 10) { session.toast != nil && session.composers.isEmpty }
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "undo")
        if case let .queued(id) = session.toast { session.undoSend(id) }
        let back = await wait(seconds: 5) { composer(subject)?.model.editor.isReady == true }
        let text = await composer(subject)?.model.editor.webView.callAsyncJavaScriptText() ?? ""
        let sentCount = await fake.callCount(.send)
        check("undo send", queued && back && text.contains("Привет") && sentCount == 0,
              "queued=\(queued) back=\(back) text=\(text.contains("Привет")) attachments=\(composer(subject)?.model.attachments.count ?? -1)")

        composer(subject)?.send()
        let arrived = await waitServer(.sent, subject, count: 1, seconds: 20)
        let header = await onServer(.sent, subject).first
        let original = await fake.headersByMailbox().values.joined().first { $0.subject == row.subject }
        check("reply is sent into the thread", arrived && header?.inReplyTo != nil && header?.inReplyTo == original?.rfcMessageID
              && header?.hasAttachments == true, "size=\(header?.size ?? 0)")
        let settled = await wait(seconds: 5) { session.localDrafts.isEmpty && session.toast == .sent }
        check("outbox is empty", settled)

        // A draft: the window is closed and it is on the server; opened from the list, it continues.
        session.compose()
        _ = await wait(seconds: 5) { composer("")?.model.editor.isReady == true }
        guard let draft = composer("") else { return check("new message opens", false) }
        // Type the addresses: the tokens are checked, not only the model.
        if let field = find(GrowingTokenField.self, in: draft.window.contentView) {
            draft.window.makeFirstResponder(field)
            (field.currentEditor() as? NSTextView)?.insertText("Ann <ann@example.com>, bob@example.com,", replacementRange: NSRange(location: 0, length: 0))
            draft.window.makeFirstResponder(nil)
        }
        try? await Task.sleep(for: .milliseconds(300))
        check("addresses are typed", draft.model.to == [EmailAddress(name: "Ann", email: "ann@example.com"), EmailAddress(email: "bob@example.com")],
              "\(draft.model.to.map(\.email))")
        snapshotWindows(named: "addresses")
        draft.model.to = [EmailAddress(name: "Ann", email: "ann@example.com")]
        draft.model.subject = "Debug draft"
        await draft.model.editor.insert("<p>Черновик</p>")
        draft.window.performClose(nil)
        let saved = await waitServer(.drafts, "Debug draft", count: 1, seconds: 10)
        check("draft reaches the server", saved && session.composers.isEmpty)
        let inbox = session.selectedMailboxID
        session.selectedMailboxID = session.sidebar.roleNodes.first { $0.role == .drafts }?.id
        let listed = await wait(seconds: 10) { session.messageList.rows.contains { $0.subject == "Debug draft" } }
        session.selectedMessageID = session.messageList.rows.first { $0.subject == "Debug draft" }?.id
        _ = await wait(seconds: 5) { if case .loaded = session.reader.state { true } else { false } }
        try? await Task.sleep(for: .seconds(1))
        snapshotWindows(named: "drafts")
        session.reply(.reply)
        let resumed = await wait(seconds: 5) { composer("Debug draft")?.model.editor.isReady == true }
        check("draft is edited again", listed && resumed && composer("Debug draft")?.model.to.first?.email == "ann@example.com")

        // Without a network the message waits, then goes; the draft disappears from the server.
        await fake.setPersistentFailure(.offline)
        composer("Debug draft")?.send()
        let waiting = await wait(seconds: 15) { session.outgoingCount == 1 && session.status.connection == .offline && session.toast == nil }
        snapshotWindows(named: "outbox-offline")
        await fake.clearFailures()
        await session.engine.networkBecameAvailable()
        let sent = await waitServer(.sent, "Debug draft", count: 1, seconds: 15)
        let removed = await waitServer(.drafts, "Debug draft", count: 0, seconds: 10)
        check("offline message goes out", waiting && sent && removed, "waiting=\(waiting) sent=\(sent) draftRemoved=\(removed)")

        // Quitting the app: a message that could still be undone goes, an open one is saved.
        session.compose()
        _ = await wait(seconds: 5) { composer("")?.model.editor.isReady == true }
        composer("")?.model.to = [EmailAddress(email: "ann@example.com")]
        composer("")?.model.subject = "Debug quit"
        composer("Debug quit")?.send()
        _ = await wait(seconds: 5) { session.outgoingCount == 1 }
        session.compose()
        _ = await wait(seconds: 5) { composer("")?.model.editor.isReady == true }
        composer("")?.model.subject = "Debug open"
        await session.finishOutgoing(timeout: .seconds(10))
        let left = await onServer(.sent, "Debug quit").count == 1
        let kept = await onServer(.drafts, "Debug open").count == 1
        check("quit sends and saves", left && kept, "sent=\(left) saved=\(kept)")
        session.selectedMailboxID = inbox
        _ = await wait(seconds: 5) { !session.messageList.rows.isEmpty }
        try? FileManager.default.removeItem(at: big)
    }

    /// What to search for: `-debug-search word` or the default set for the demo mailbox (including "е" in place
    /// of "ё").
    private static func searchProbes(arguments: [String], fake: Bool) -> [String] {
        if let index = arguments.firstIndex(of: "-debug-search"), index + 1 < arguments.count {
            return [arguments[index + 1]]
        }
        return fake ? ["report", "встреча", "priya q4"] : []
    }

    /// `-debug-calendar`: the calendar section in every view and both themes, with checks of what is on it. Meant
    /// for the demo mailbox, whose calendar is known.
    private static func calendarSnapshots(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil && model.calendar != nil }), let calendar = model.calendar else {
            return check("calendar: opens", false)
        }
        model.section = .calendar
        calendar.mode = .week
        calendar.showToday()
        let loaded = await wait(seconds: 10) { !calendar.occurrences.isEmpty && !calendar.isSyncing }
        check("calendar: the week has events", loaded, "\(calendar.occurrences.count) events in \(calendar.calendars.count) calendars")
        let standups = calendar.occurrences.filter { $0.title == "Team standup" }
        check("calendar: a series skips its cancelled day", standups.count == 4, "\(standups.count)")
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            calendar.mode = .week
            try? await Task.sleep(for: .milliseconds(700))
            snapshotWindows(named: "calendar-week-\(name)")
            // The sleep ends only once the main thread is free again: what it takes beyond its own length went
            // into drawing the month.
            let started = ContinuousClock.now
            calendar.mode = .month
            try? await Task.sleep(for: .milliseconds(50))
            let drawing = ContinuousClock.now - started - .milliseconds(50)
            check("calendar: the month is drawn quickly (\(name))", drawing < .milliseconds(250), "\(drawing)")
            try? await Task.sleep(for: .milliseconds(650))
            snapshotWindows(named: "calendar-month-\(name)")
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        calendar.mode = .day
        if let review = calendar.occurrences.first(where: { $0.title.hasPrefix("Design review") }) ?? calendar.occurrences.first {
            calendar.show(review.start, mode: .day)
            _ = await wait(seconds: 5) { calendar.occurrences.contains { $0.id == review.id } }
            calendar.selection = review.id + "@\(calendar.anchor.timeIntervalSince1970)"
        }
        try? await Task.sleep(for: .milliseconds(1200))
        snapshotWindows(named: "calendar-day-card")
        calendar.selection = nil
        if let team = calendar.calendars.first(where: { $0.name == "Product team" }) {
            calendar.show(Date(), mode: .week)
            _ = await wait(seconds: 5) { calendar.occurrences.contains { $0.calendar == team.id } }
            let before = calendar.occurrences.count
            calendar.setVisible(team, false)
            let hidden = await wait(seconds: 5) { calendar.occurrences.count < before && !calendar.occurrences.contains { $0.calendar == team.id } }
            check("calendar: a hidden calendar leaves the grid", hidden, "\(before) → \(calendar.occurrences.count)")
            calendar.setVisible(team, true)
        }
        model.section = .mail
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "calendar-back-to-mail")
        NSApp.appearance = nil
        log("DONE")
    }

    private static func wait(seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        log("\(passed ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " — " + detail)")
    }

    /// A separate process draws the content of WKWebView, and `cacheDisplay` sometimes captures it empty. So
    /// the message body is also captured by WebKit itself, in the file `web-<name>.png`.
    private static func snapshotWebView(named name: String, in window: NSWindow? = nil) async {
        func find(_ view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            for sub in view.subviews { if let web = find(sub) { return web } }
            return nil
        }
        guard let web = (window.map { [$0] } ?? NSApp.windows.filter { !($0 is ComposeWindow) }).lazy.compactMap({ $0.contentView.flatMap(find) }).first else {
            log("web \(name): no web view")
            return
        }
        let image: NSImage? = await withCheckedContinuation { continuation in
            web.takeSnapshot(with: nil) { image, _ in continuation.resume(returning: image) }
        }
        guard let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            log("web \(name): snapshot failed")
            return
        }
        try? png.write(to: outputFolder.appendingPathComponent("web-\(name).png"))
        log("web \(name): \(Int(web.frame.width))x\(Int(web.frame.height)) loading=\(web.isLoading) bytes=\(png.count)")
    }

    private static func snapshotWindows(named name: String) {
        for (index, window) in NSApp.windows.enumerated() where window.isVisible {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = outputFolder.appendingPathComponent("snapshot-\(name)-\(index).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            log("snapshot \(url.path)")
        }
    }

    /// `-debug-keychain-selftest`: write, read and delete a password in Keychain (like TokenStore).
    private static func keychainSelfTest() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.zestmail.mac.selftest",
            kSecAttrAccount as String: "selftest",
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data("ok".utf8)
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        var read = query
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let readStatus = SecItemCopyMatching(read as CFDictionary, &result)
        let value = (result as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? "nil"
        let deleteStatus = SecItemDelete(query as CFDictionary)
        log("keychain add=\(addStatus) read=\(readStatus) value=\(value) delete=\(deleteStatus)")
    }

    private static func log(_ line: String) {
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        let url = outputFolder.appendingPathComponent("log.txt")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
        NSLog("[ZestMail debug] %@", line)
    }
}
private extension WKWebView {
    func callAsyncJavaScriptText(_ script: String = "return document.body.innerText") async -> String {
        (try? await callAsyncJavaScript(script, contentWorld: .defaultClient)) as? String ?? ""
    }
}
#endif
