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
        // `-debug-output <name>`: a folder of its own, for several self-checks at the same time.
        if let index = arguments.firstIndex(of: "-debug-output"), index + 1 < arguments.count {
            return FileManager.default.temporaryDirectory.appendingPathComponent("zestmail-debug-" + arguments[index + 1], isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent(
            "zestmail-debug" + (arguments.contains("-fake-folders") ? "-folders" : "") + (arguments.contains("-fake-accounts") ? "-accounts" : ""),
            isDirectory: true)
    }

    private static var hasRun = false

    /// Called every time the main window appears; the scenarios run once per launch.
    static func run(model: AppModel, arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard !hasRun else { return }
        hasRun = true
        // `-debug-unseen`: the check takes neither the screen nor the pointer from the person at the Mac. Its own clicks and
        // keys still arrive, and `cacheDisplay` draws the window as it is.
        if arguments.contains("-debug-unseen") { for window in NSApp.windows { window.alphaValue = 0.02; window.ignoresMouseEvents = true } }
        if arguments.contains("-debug-keychain-selftest") { keychainSelfTest() }
        if arguments.contains("-debug-live-send") { Task { await liveSend(model: model) } }
        if arguments.contains("-debug-calendar") { Task { await calendarSnapshots(model: model) } }
        if arguments.contains("-debug-settings") { Task { await settingsScenario(model: model) } }
        if arguments.contains("-debug-mail-actions") { Task { await mailActionsScenario(model: model) } }
        if arguments.contains("-debug-selection") { Task { await selectionScenario(model: model) } }
        if arguments.contains("-debug-reading") { Task { await readingScenario(model: model) } }
        if arguments.contains("-debug-identities") { Task { await identitiesScenario(model: model) } }
        if arguments.contains("-debug-screening") { Task { await screeningScenario(model: model) } }
        if arguments.contains("-debug-scheduler") { Task { await schedulerScenario(model: model) } }
        if arguments.contains("-debug-smart-inbox") { Task { await smartInboxScenario(model: model) } }
        if arguments.contains("-debug-splits") { Task { await splitsScenario(model: model) } }
        if arguments.contains("-debug-recipients") { Task { await recipientsScenario(model: model) } }
        if arguments.contains("-debug-people") { Task { await peopleScenario(model: model) } }
        if arguments.contains("-debug-perf") { Task { await performanceScenario(model: model) } }
        if arguments.contains("-debug-list-look") { Task { await listLookScenario(model: model) } }
        if arguments.contains("-debug-notification-access") { Task { await notificationAccessScenario(model: model) } }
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
            // An event of the demo calendar may be due right now, depending on the time of day: that is not mail.
            let mail = center.posted.filter { if case .event = $0.target { false } else { true } }
            check("first load is silent", mail.isEmpty, "\(mail.map(\.target.identifier)), all=\(center.posted.count)")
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
            check("accounts: ⌘1 and ⌘2 switch", first && second, "first=\(first) second=\(second) section=\(model.section.rawValue)")
            // The View menu has the same keys for the mail and the calendar; the rest is about the mail.
            model.section = .mail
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

    static var mainWindow: NSWindow? { NSApp.windows.first { $0.isVisible && $0.isMailWindow } }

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
        // Under the traffic lights, the account and the Mail / Calendar switch.
        let header = 160.0, rows = [191.0, 222.0]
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

    static func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) -> NSEvent? {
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
        check("smart: stranger is new", await wait(seconds: 20) { section() == .people },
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
        let automatic = await wait(seconds: 3) { section() == .people }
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
            // A window that already fills the screen has nowhere to grow.
            let original = window.frame
            if let screen = window.screen?.visibleFrame, original.width > screen.width - 60 {
                window.setFrame(screen.insetBy(dx: 100, dy: 60), display: true)
                try? await Task.sleep(for: .milliseconds(300))
            }
            defer { window.setFrame(original, display: true) }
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
        let settings = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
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
        // Type the addresses: the chips are checked, not only the model.
        if let field = find(RecipientInput.self, in: draft.window.contentView) {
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
            _ = await wait(seconds: 5) { calendar.occurrences.count == before }
        }
        await calendarEditing(model: model, calendar: calendar)
        await calendarTransfers(model: model, calendar: calendar)
        await calendarDragging(calendar: calendar)
        await calendarMouse(calendar: calendar)
        await calendarInvitations(model: model, calendar: calendar)
        model.section = .calendar
        calendar.showToday()
        // ⌘N: an event here, a message in the mail.
        if let window = mainWindow, let commandN = key(45, "n", .command, in: window) {
            let taken = calendar.handleKey(commandN, in: window)
            check("calendar: ⌘N makes an event", taken && calendar.editor.form?.isNew == true)
            calendar.editor.cancelForm()
            _ = await wait(seconds: 3) { window.attachedSheet == nil }
        }
        model.section = .mail
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: "calendar-back-to-mail")
        await calendarMenu(model: model, calendar: calendar)
        await calendarStage4(model: model, calendar: calendar)
        NSApp.appearance = nil
        log("DONE")
    }

    /// Edits through the model, as the buttons and the keys make them; the questions are answered here or by pressing
    /// the buttons of the real dialogs.
    private static func calendarEditing(model: AppModel, calendar: CalendarModel) async {
        let editor = calendar.editor, realAsk = editor.ask
        guard let window = mainWindow, let backend = model.environment.fakeConnector?.mailboxes.first?.calendar else {
            return check("calendar: editing", false, "no demo calendar")
        }
        func found(_ title: String) -> [EventOccurrence] { calendar.occurrences.filter { $0.title == title } }
        func settle() async { try? await Task.sleep(for: .milliseconds(500)) }
        func dialog() -> NSWindow? { window.attachedSheet?.attachedSheet ?? window.attachedSheet }
        func press(_ title: String) async -> Bool {
            func button(_ view: NSView?) -> NSButton? {
                guard let view else { return nil }
                if let button = view as? NSButton, button.title == title { return button }
                return view.subviews.lazy.compactMap { button($0) }.first
            }
            guard await wait(seconds: 3, { button(dialog()?.contentView) != nil }), let found = button(dialog()?.contentView) else { return false }
            try? await Task.sleep(for: .milliseconds(400))
            found.performClick(nil)
            return true
        }
        let day = calendar.days[min(1, calendar.days.count - 1)]
        func at(_ hour: Int, _ minute: Int = 0, on day: Date) -> Date {
            calendar.calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }

        // Creating: the form, a guest that is not an address, then the event.
        editor.newEvent(on: day, minute: 16 * 60 + 20)
        guard let form = editor.form else { return check("calendar: the editor opens", false) }
        check("calendar: a new event starts at a quarter and lasts an hour", form.start == at(16, 15, on: day) && form.end == at(17, 15, on: day))
        check("calendar: a new event goes to the primary calendar", calendar.calendar(form.calendar)?.isPrimary == true)
        form.title = "Debug planning"
        form.location = "Room Porto"
        form.guests = [EmailAddress(name: "Maya Chen", email: "maya@northwind.example"), EmailAddress(email: "nobody")]
        form.notes = "Bring the numbers.\nSecond line."
        await editor.save()
        check("calendar: a wrong guest is reported in the editor", editor.form != nil && form.problem?.contains("nobody") == true && found("Debug planning").isEmpty)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            await settle()
            snapshotWindows(named: "calendar-editor-\(name)")
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        form.guests.removeLast()
        let saving = Task { await editor.save() }
        let asksGuests = await wait(seconds: 3) { window.attachedSheet?.attachedSheet != nil }
        await settle()
        snapshotWindows(named: "calendar-guests-question")
        await snapshotDark(named: "calendar-guests-question-dark")
        let sent = await press("Send")
        await saving.value
        let created = await wait(seconds: 3) { found("Debug planning").count == 1 }
        check("calendar: creating asks about guests and adds the event", asksGuests && sent && created && editor.form == nil && editor.toast?.text == "Event created")
        _ = await wait(seconds: 3) { window.attachedSheet == nil }
        await settle()
        snapshotWindows(named: "calendar-created-toast")
        let notified = await waitFor(seconds: 5) { await backend.writes.last?.notify == .all }
        check("calendar: the guests are written to", notified)

        // Moving with the drag of the grid, and back.
        editor.ask = { _ in 1 }
        guard let event = found("Debug planning").first else { return }
        editor.move(event, days: 1, minutes: -128)
        await settle()
        snapshotWindows(named: "calendar-drag-light")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        await settle()
        snapshotWindows(named: "calendar-drag-dark")
        NSApp.appearance = NSAppearance(named: .aqua)
        let untouched = found("Debug planning").first?.start == event.start
        await editor.drop()
        let target = at(14, 0, on: calendar.calendar.date(byAdding: .day, value: 1, to: day) ?? day)
        let moved = await wait(seconds: 3) { found("Debug planning").first?.start == target }
        check("calendar: a dragged event moves by steps", untouched && moved, "\(found("Debug planning").first.map { "\($0.start)" } ?? "-")")
        if let key = key(6, "z", .command, in: window) { check("calendar: ⌘Z is taken", calendar.handleKey(key, in: window)) }
        let back = await wait(seconds: 3) { found("Debug planning").first?.start == event.start }
        check("calendar: undo returns the old time", back)
        if let event = found("Debug planning").first {
            editor.resize(event, on: day, minutes: 34)
            await editor.drop()
            let longer = await wait(seconds: 3) { found("Debug planning").first?.end == at(17, 45, on: day) }
            check("calendar: resizing changes the end only", longer && found("Debug planning").first?.start == event.start)
            await editor.undo()
            _ = await wait(seconds: 3) { found("Debug planning").first?.end == event.end }
            editor.move(event, days: 1)
            let cancelled = key(53, "\u{1b}", in: window).map { calendar.handleKey($0, in: window) } ?? false
            // The mouse goes on until it is released.
            editor.move(event, days: 2)
            await editor.drop()
            check("calendar: Esc cancels a drag", cancelled && editor.drag == nil && found("Debug planning").first?.start == event.start)
        }

        // Keys on an open card, and an edit in the form.
        func open(_ event: EventOccurrence, _ day: Date) { calendar.selection = event.id + "@\(day.timeIntervalSince1970)" }
        if let event = found("Debug planning").first, let enter = key(36, "\r", in: window), let delete = key(51, "\u{7f}", in: window) {
            open(event, day)
            let taken = calendar.handleKey(enter, in: window)
            let opened = await wait(seconds: 3) { editor.form?.occurrence?.id == event.id }
            check("calendar: ⏎ opens the editor", taken && opened && editor.form?.patch == EventPatch() && editor.form?.notes == "Bring the numbers.\nSecond line.")
            editor.form?.title = "Debug review"
            await editor.save()
            check("calendar: the editor changes the event", await wait(seconds: 3) { found("Debug review").count == 1 && found("Debug planning").isEmpty })
            _ = await wait(seconds: 3) { window.attachedSheet == nil }
            if let event = found("Debug review").first { open(event, day) }
            _ = calendar.handleKey(delete, in: window)
            check("calendar: ⌫ deletes", await wait(seconds: 3) { found("Debug review").isEmpty })
        }

        // A series.
        editor.ask = realAsk
        let count = found("Team standup").count
        guard let standup = found("Team standup").first else { return check("calendar: standup", false) }
        let deleting = Task { await editor.delete(standup) }
        _ = await wait(seconds: 3) { window.attachedSheet != nil }
        await settle()
        snapshotWindows(named: "calendar-scope-question")
        await snapshotDark(named: "calendar-scope-question-dark")
        let pressed = await press("This Event")
        await deleting.value
        let fewer = await wait(seconds: 3) { found("Team standup").count == count - 1 }
        check("calendar: deleting one occurrence", pressed && fewer, "\(count) → \(found("Team standup").count)")
        await editor.undo()
        check("calendar: undo returns the occurrence", await wait(seconds: 3) { found("Team standup").count == count }, "\(found("Team standup").count)")
        let doubtful = Task { if let event = found("Team standup").first { await editor.delete(event) } }
        let cancelled = await press("Cancel")
        await doubtful.value
        await settle()
        check("calendar: Cancel in the question changes nothing", cancelled && found("Team standup").count == count)

        editor.ask = { if case let .scope(_, _, scopes) = $0 { scopes.firstIndex(of: .all) } else { 1 } }
        if let event = found("Team standup").first {
            await editor.edit(event)
            check("calendar: the rule of the series is recognized", editor.form?.repeats == .weekdays, editor.form?.repeats.rawValue ?? "-")
            editor.form?.title = "Debug standup"
            await editor.save()
            let renamed = await wait(seconds: 3) { found("Debug standup").count == count && found("Team standup").isEmpty }
            check("calendar: an edit of all events", renamed, "\(found("Debug standup").count) of \(count)")
            await editor.undo()
            _ = await wait(seconds: 3) { found("Team standup").count == count }
        }

        // A rule the editor cannot say stays as it is; a fixed day is explained.
        if let event = found("1:1 with Jonas").first {
            await editor.edit(event)
            check("calendar: an unusual rule stays custom", editor.form?.repeats == .custom && editor.form?.patch.recurrence == nil)
            editor.cancelForm()
        }
        editor.newEvent(on: day, minute: 18 * 60)
        editor.form?.title = "Debug monthly"
        editor.form?.repeats = .monthly
        await editor.save()
        _ = await wait(seconds: 3) { !found("Debug monthly").isEmpty }
        if let event = found("Debug monthly").first {
            editor.ask = { if case let .scope(_, _, scopes) = $0 { scopes.firstIndex(of: .following) } else { 1 } }
            await editor.edit(event)
            check("calendar: a new series is read back", editor.form?.repeats == .monthly)
            editor.cancelForm()
            await editor.delete(event)
            check("calendar: deleting this and following", await wait(seconds: 3) { found("Debug monthly").isEmpty })
        }

        // Someone's fixed day of the month cannot be moved as a whole.
        if let primary = calendar.calendars.first(where: \.isPrimary) {
            editor.ask = { if case let .scope(_, _, scopes) = $0 { scopes.firstIndex(of: .all) } else { 1 } }
            let number = calendar.calendar.component(.day, from: day)
            await backend.put(RemoteEvent(id: .init("debug-fixed"), title: "Debug fixed", time: .timed(start: at(8, on: day), end: at(9, on: day), timeZone: calendar.zone.identifier),
                                          recurrence: ["RRULE:FREQ=MONTHLY;BYMONTHDAY=\(number)"]), in: RemoteCalendarID(primary.name))
            calendar.refresh()
            _ = await wait(seconds: 5) { !found("Debug fixed").isEmpty }
            if let event = found("Debug fixed").first {
                editor.move(event, days: 1)
                await editor.drop()
                await settle()
                check("calendar: a series on a fixed day explains itself", editor.notice?.contains("fixed day") == true && found("Debug fixed").first?.start == event.start)
                snapshotWindows(named: "calendar-fixed-day")
            } else { check("calendar: a series on a fixed day explains itself", false, "no event") }
        }

        // A calendar that cannot be edited.
        if let holidays = calendar.calendars.first(where: { !$0.canEdit }) {
            calendar.show(calendar.calendar.date(from: DateComponents(year: calendar.calendar.component(.year, from: Date()), month: 1, day: 1)) ?? Date())
            _ = await wait(seconds: 5) { calendar.occurrences.contains { $0.calendar == holidays.id } }
            if let event = calendar.occurrences.first(where: { $0.calendar == holidays.id }) {
                let before = calendar.occurrences
                editor.move(event, days: 1)
                let refusesDrag = editor.drag == nil
                await editor.edit(event)
                await editor.delete(event)
                await settle()
                check("calendar: a read-only calendar refuses", !editor.canEdit(event) && refusesDrag && editor.form == nil && calendar.occurrences == before)
            } else { check("calendar: a read-only calendar refuses", false, "no event") }
            calendar.showToday()
        }

        // The server refuses an edit.
        await backend.failWrites(with: BackendError.server(status: 403, message: "No."))
        editor.newEvent(on: day, minute: 18 * 60)
        editor.form?.title = "Debug refused"
        await editor.save()
        let failed = await wait(seconds: 5) { calendar.statuses.values.contains { $0.lastWriteFailure != nil } }
        let gone = await wait(seconds: 5) { found("Debug refused").isEmpty }
        await settle()
        snapshotWindows(named: "calendar-refused")
        await backend.failWrites(with: nil)
        check("calendar: a refused edit is reported and taken back", failed && gone)
        for account in calendar.statuses.keys { calendar.dismissWriteFailure(of: account) }
        check("calendar: the report can be dismissed", await wait(seconds: 3) { calendar.statuses.values.allSatisfy { $0.lastWriteFailure == nil } })
        editor.ask = realAsk
    }

    /// Invitations: the card in the mail in every state, the answers from there and from the calendar.
    private static func calendarInvitations(model: AppModel, calendar: CalendarModel) async {
        let editor = calendar.editor, realAsk = editor.ask
        defer { editor.ask = realAsk }
        guard let window = mainWindow, let session = model.session, let connector = model.environment.fakeConnector,
              let own = calendar.calendars.first(where: \.isPrimary) else { return check("invitations: demo", false) }
        let mail = connector.backend, backend = connector.mailboxes[0].calendar, list = session.messageList
        let place = RemoteCalendarID(own.name), me = connector.mailboxes[0].email
        let maya = EmailAddress(name: "Maya Chen", email: "maya@northwind.example"), jonas = EmailAddress(name: "Jonas Weber", email: "jonas@northwind.example")
        // Next week: the invitations of this one may be over.
        let base = calendar.calendar.date(byAdding: .day, value: 8, to: calendar.calendar.startOfDay(for: Date())) ?? Date()
        func time(_ hour: Int, _ minutes: Int = 60) -> EventTime {
            let start = calendar.calendar.date(bySettingHour: hour, minute: 0, second: 0, of: base) ?? base
            return .timed(start: start, end: start.addingTimeInterval(Double(minutes) * 60), timeZone: calendar.zone.identifier)
        }
        func event(_ id: String, _ title: String, _ hour: Int, sequence: Int = 0) -> RemoteEvent {
            RemoteEvent(id: .init(id), title: title, location: "Room Porto", time: time(hour), organizer: maya,
                        attendees: [EventAttendee(email: me, isSelf: true), EventAttendee(email: maya.email, name: maya.name, response: .accepted, isOrganizer: true),
                                    EventAttendee(email: jonas.email, name: jonas.name)], sequence: sequence)
        }
        func deliver(_ subject: String, _ event: RemoteEvent, _ method: ICalendar.Method = .request, from: EmailAddress? = nil, after parent: RemoteMessageID? = nil) async -> RemoteMessageID? {
            try? await mail.deliver(from: from ?? maya, subject: subject, text: "Hi Alex,\n\nThe details are in the invitation.\n\n\((from ?? maya).displayName)",
                                    attachments: [.invitation(to: event, method: method)], replyingTo: parent)
        }
        func open(_ subject: String) async -> InvitationModel? {
            guard await wait(seconds: 20, { list.rows.contains { $0.subject == subject } }), let row = list.rows.first(where: { $0.subject == subject }) else { return nil }
            session.selectedMessageID = row.id
            guard await wait(seconds: 10, { session.reader.invitation.invitation != nil }) else { return nil }
            return session.reader.invitation
        }
        func state(_ invitation: InvitationModel?) -> InvitationModel.State? { invitation?.state(isOwn: { session.isOwn($0) }) }
        func settle() async { try? await Task.sleep(for: .milliseconds(500)) }
        func both(_ name: String) async {
            await settle()
            snapshotWindows(named: "invitation-\(name)-light")
            await snapshotDark(named: "invitation-\(name)-dark")
        }
        func found(_ title: String) -> [EventOccurrence] { calendar.occurrences.filter { $0.title == title } }

        NSApp.appearance = NSAppearance(named: .aqua)
        model.section = .mail
        for account in calendar.statuses.keys { calendar.dismissWriteFailure(of: account) }

        // The card has room for one row of buttons without the panel, and not beside it.
        let hasPanel = session.hubspot?.isPanelShown == true
        if hasPanel { session.hubspot?.toggle() }

        // In the calendar already.
        let before = calendar.unansweredCount
        await backend.put(event("debug-budget", "Debug budget", 10), in: place)
        calendar.refresh()
        check("invitations: a new one is counted", await wait(seconds: 5) { calendar.unansweredCount == before + 1 }, "\(before) → \(calendar.unansweredCount)")
        _ = await deliver("Invitation: Debug budget", event("debug-budget", "Debug budget", 10))
        let lookups = await backend.lookups
        guard let budget = await open("Invitation: Debug budget") else { return check("invitations: the message shows its invitation", false) }
        _ = await wait(seconds: 3) { budget.invitation?.standing == .current }
        check("invitations: the message shows its invitation", budget.invitation?.standing == .current && budget.invitation?.myResponse == .needsAction && state(budget) == .canAnswer,
              "\(String(describing: budget.invitation?.standing)) \(String(describing: state(budget)))")
        check("invitations: the row in the list is marked", await wait(seconds: 3) { list.rows.first { $0.subject == "Invitation: Debug budget" }?.hasInvitation == true }
              && list.rows.first { !$0.hasAttachments }?.hasInvitation == false)
        check("invitations: an event that is here is not asked for", await backend.lookups == lookups)
        await both("current")

        // Y, the count, ⌘Z.
        let yes = key(16, "y", in: window).map { session.handleKey($0, in: window) } ?? false
        let accepted = await wait(seconds: 3) { budget.invitation?.occurrence?.myResponse == .accepted && budget.invitation?.myResponse == .accepted }
        check("invitations: Y in the mail accepts", yes && accepted && editor.toast?.text == "Invitation accepted")
        check("invitations: an answer lowers the count", await wait(seconds: 3) { calendar.unansweredCount == before }, "\(calendar.unansweredCount)")
        let answered = await waitFor(seconds: 5) { await backend.events(in: place).first { $0.id.rawValue == "debug-budget" }?.myResponse == .accepted }
        check("invitations: the answer reaches the server", answered)
        await both("accepted")
        let undone = key(6, "z", .command, in: window).map { calendar.handleUndoKey($0, in: window) } ?? false
        check("invitations: ⌘Z in the mail takes the answer back", await wait(seconds: 3) { budget.invitation?.myResponse == .needsAction && calendar.unansweredCount == before + 1 } && undone)
        for (code, letter, response) in [(UInt16(46), "m", AttendeeResponse.tentative), (45, "n", .declined)] {
            let taken = key(code, letter, in: window).map { session.handleKey($0, in: window) } ?? false
            check("invitations: \(letter.uppercased()) in the mail", await wait(seconds: 3) { budget.invitation?.myResponse == response } && taken)
        }
        budget.respond(.needsAction)
        _ = await wait(seconds: 3) { budget.invitation?.myResponse == .needsAction }

        // Refused by the server while the mail is on the screen.
        _ = await waitFor(seconds: 5) { await backend.events(in: place).first { $0.id.rawValue == "debug-budget" }?.myResponse == .needsAction }
        await backend.failWrites(with: BackendError.server(status: 403, message: "No."))
        budget.respond(.accepted)
        let told = await wait(seconds: 5) { session.notice?.contains("send your answer") == true && budget.invitation?.myResponse == .needsAction }
        check("invitations: a refused answer is reported in the mail", told, session.notice ?? "-")
        await settle()
        snapshotWindows(named: "invitation-refused")
        await backend.failWrites(with: nil)
        for account in calendar.statuses.keys { calendar.dismissWriteFailure(of: account) }

        // The way to the calendar.
        calendar.mode = .week
        budget.showInCalendar()
        let shown = await wait(seconds: 6) { model.section == .calendar && calendar.selectedOccurrence?.title == "Debug budget" }
        check("invitations: Show in Calendar opens the day and the card", shown && calendar.days.contains(calendar.calendar.startOfDay(for: base)))
        await both("card")

        // The keys of the card. Without a card M is the month.
        let maybe = key(46, "m", in: window).map { calendar.handleKey($0, in: window) } ?? false
        check("invitations: M on the card answers maybe", await wait(seconds: 3) { found("Debug budget").first?.myResponse == .tentative } && maybe && calendar.mode == .week)
        check("invitations: the card stays open after an answer", calendar.selectedOccurrence != nil)
        await settle()
        snapshotWindows(named: "invitation-card-maybe")
        _ = key(45, "n", in: window).map { calendar.handleKey($0, in: window) }
        check("invitations: N on the card declines", await wait(seconds: 3) { found("Debug budget").first?.myResponse == .declined })
        calendar.selection = nil
        _ = key(46, "m", in: window).map { calendar.handleKey($0, in: window) }
        check("invitations: M without a card is the month", calendar.mode == .month)
        calendar.mode = .week

        // A series: the whole of it from the mail, one of it from the calendar.
        var daily = event("debug-daily", "Debug daily", 15)
        daily.recurrence = ["RRULE:FREQ=DAILY;COUNT=3"]
        await backend.put(daily, in: place)
        calendar.refresh()
        calendar.show(base, mode: .month)
        _ = await wait(seconds: 5) { found("Debug daily").count == 3 }
        func answers() -> [AttendeeResponse?] { found("Debug daily").sorted { $0.start < $1.start }.map(\.myResponse) }
        _ = await deliver("Invitation: Debug daily", daily)
        model.section = .mail
        let series = await open("Invitation: Debug daily")
        _ = await wait(seconds: 3) { state(series) == .canAnswer }
        await both("series")
        series?.respond(.accepted)
        check("invitations: a series is answered whole from the mail", await wait(seconds: 3) { answers() == [.accepted, .accepted, .accepted] }, "\(answers().count)")
        var asked: [Question] = []
        editor.ask = { asked.append($0); return 0 }
        if let second = found("Debug daily").sorted(by: { $0.start < $1.start }).dropFirst().first {
            await editor.respond(to: second, .declined)
            check("invitations: one occurrence is answered on its own", await wait(seconds: 3) { answers() == [.accepted, .declined, .accepted] } && asked.count == 1)
            await editor.undo()
            check("invitations: undo of one occurrence", await wait(seconds: 3) { answers() == [.accepted, .accepted, .accepted] })
            editor.ask = { if case let .scope(_, _, scopes) = $0 { scopes.firstIndex(of: .all) } else { nil } }
            if let second = found("Debug daily").sorted(by: { $0.start < $1.start }).dropFirst().first { await editor.respond(to: second, .tentative) }
            check("invitations: all occurrences from the calendar", await wait(seconds: 3) { answers() == [.tentative, .tentative, .tentative] })
            // The real question, in both themes.
            editor.ask = realAsk
            model.section = .calendar
            await settle()
            if let second = found("Debug daily").first {
                let asking = Task { await editor.respond(to: second, .declined) }
                _ = await wait(seconds: 3) { window.attachedSheet != nil }
                await both("question")
                if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
                await asking.value
                await settle()
                check("invitations: a cancelled question changes nothing", answers() == [.tentative, .tentative, .tentative])
            }
            model.section = .mail
        } else { check("invitations: one occurrence is answered on its own", false, "no event") }

        // Not here yet: on the server only, asked for once.
        await backend.put(event("debug-late", "Debug late", 12), in: place)
        let asksBefore = await backend.lookups
        _ = await deliver("Invitation: Debug late", event("debug-late", "Debug late", 12))
        let late = await open("Invitation: Debug late")
        check("invitations: an event that is not here is looked up", state(late) == .lookingUp || state(late) == .canAnswer, "\(String(describing: state(late)))")
        snapshotWindows(named: "invitation-looking")
        let arrived = await wait(seconds: 5) { state(late) == .canAnswer }
        check("invitations: the event is fetched with one request", arrived && late?.lookup == .notNeeded, "\(await backend.lookups - asksBefore) requests")

        // In no calendar at all; and in an account without calendars.
        _ = await deliver("Invitation: Debug nowhere", event("debug-nowhere", "Debug nowhere", 13))
        let nowhere = await open("Invitation: Debug nowhere")
        let missing = await wait(seconds: 5) { state(nowhere) == .notInCalendar }
        let asks = await backend.lookups
        try? await Task.sleep(for: .seconds(2))
        let asksLater = await backend.lookups
        check("invitations: a missing event is said to be missing, and asked for once", missing && nowhere?.lookup == .missing && nowhere?.invitation?.occurrence == nil && asksLater == asks)
        await both("missing")
        let keyless = key(16, "y", in: window).map { session.handleKey($0, in: window) } ?? true
        check("invitations: Y does nothing without an answer to give", !keyless)
        if let id = session.selectedMessageID {
            let plain = InvitationModel(store: calendar.store, link: nil)
            plain.show(id)
            check("invitations: an account without calendars", state(plain) == .noCalendar && plain.lookup == .notNeeded)
            plain.cancel()
        }

        // An update of the event in the same conversation: each message has its own card.
        await backend.put(event("debug-moved", "Debug moved", 17, sequence: 2), in: place)
        calendar.refresh()
        let first = await deliver("Invitation: Debug moved", event("debug-moved", "Debug moved", 16))
        _ = await wait(seconds: 20) { list.rows.contains { $0.subject == "Invitation: Debug moved" } }
        _ = await deliver("Updated invitation: Debug moved", event("debug-moved", "Debug moved", 17, sequence: 2), after: first)
        let updated = await open("Updated invitation: Debug moved")
        _ = await wait(seconds: 5) { state(updated) == .canAnswer && session.conversation.earlier.count == 1 }
        let old = session.conversation.earlier.first.flatMap { session.conversation.reader(for: $0.id)?.invitation }
        let isOutdated = await wait(seconds: 5) { state(old) == .outdated }
        check("invitations: an outdated one offers no answer, the newer one does", isOutdated && state(updated) == .canAnswer, "\(String(describing: state(old)))")
        await both("updated")
        if let earlier = session.conversation.earlier.first?.id {
            session.selectedMessageID = earlier
            _ = await wait(seconds: 5) { state(session.reader.invitation) == .outdated }
            let keyless = key(16, "y", in: window).map { session.handleKey($0, in: window) } ?? true
            check("invitations: Y does nothing on an outdated one", state(session.reader.invitation) == .outdated && !keyless)
            await both("outdated")
        }

        // An invitation can leave the calendar; the question is about the organizer then.
        if let budget = found("Debug budget").first {
            var isAboutOrganizer = false
            editor.ask = { if case .organizer = $0 { isAboutOrganizer = true }; return 1 }
            await editor.delete(budget)
            let isGone = await wait(seconds: 3) { found("Debug budget").isEmpty }
            await editor.undo()
            check("invitations: an invitation can be deleted and returned", await wait(seconds: 3) { found("Debug budget").count == 1 } && isGone && isAboutOrganizer)
        } else { check("invitations: an invitation can be deleted and returned", false, "no event") }

        // Cancelled.
        await backend.put(event("debug-gone", "Debug gone", 9), in: place)
        calendar.refresh()
        let gone = event("debug-gone", "Debug gone", 9, sequence: 1)
        // A refresh during a synchronization joins it, and would not see the removal.
        _ = await wait(seconds: 5) { found("Debug gone").count == 1 && !calendar.isSyncing }
        await backend.remove(.init("debug-gone"), from: place)
        calendar.refresh()
        _ = await deliver("Cancelled: Debug gone", gone, .cancel)
        let cancelled = await open("Cancelled: Debug gone")
        check("invitations: a cancelled one offers no answer", await wait(seconds: 3) { state(cancelled) == .cancelled && cancelled?.invitation?.occurrence == nil } && cancelled?.lookup == .notNeeded)
        await both("cancelled")

        if hasPanel { session.hubspot?.toggle() }

        // Guests of the owner's own event.
        let alex = EmailAddress(name: "Alex Morgan", email: me)
        var review = event("debug-own", "Debug own", 11)
        review.organizer = alex
        review.attendees = [EventAttendee(email: me, response: .accepted, isSelf: true, isOrganizer: true), EventAttendee(email: jonas.email, name: jonas.name)]
        await backend.put(review, in: place)
        calendar.refresh()
        var reply = review
        reply.attendees = [EventAttendee(email: jonas.email, name: jonas.name, response: .declined, comment: "On holiday that week.")]
        _ = await deliver("Declined: Debug own", reply, .reply, from: jonas)
        let declined = await open("Declined: Debug own")
        _ = await wait(seconds: 3) { declined?.invitation?.occurrence != nil }
        check("invitations: a guest's answer is shown", state(declined) == .answered && declined?.invitation?.answers.first?.response == .declined)
        await both("reply")
        reply.time = time(14)
        reply.attendees[0].response = .tentative
        reply.attendees[0].comment = nil
        _ = await deliver("New time proposed: Debug own", reply, .counter, from: jonas)
        let proposal = await open("New time proposed: Debug own")
        _ = await wait(seconds: 3) { proposal?.invitation?.occurrence != nil }
        check("invitations: a proposed time is shown", state(proposal) == .proposedTime)
        await both("counter")
        _ = await deliver("Invitation: Debug own", review)
        let mine = await open("Invitation: Debug own")
        check("invitations: the owner's own event offers no answer", state(mine) == .organizer)
        await both("organizer")

        // The message of the demo, below the ones delivered here.
        if let row = list.rows.first(where: { $0.subject == "Invitation: Pricing sync" }) {
            session.selectedMessageID = row.id
            check("invitations: the demo mailbox has one", await wait(seconds: 5) { session.reader.invitation.invitation?.occurrence?.title == "Pricing sync" })
        } else { check("invitations: the demo mailbox has one", false) }
        session.selectedMessageID = nil
    }

    /// The items of the real menu bar: what they are called, whether they are enabled, and what their keys do. The menu
    /// bar takes a key whether or not a window has the keyboard.
    private static func calendarMenu(model: AppModel, calendar: CalendarModel) async {
        guard let window = mainWindow, let menu = NSApp.mainMenu else { return check("menu: exists", false) }
        // The sections take Option as well: the plain digits switch mailboxes.
        func modifiers(_ key: String) -> NSEvent.ModifierFlags { key == "1" || key == "2" ? [.command, .option] : .command }
        func find(_ key: String, in menu: NSMenu) -> NSMenuItem? {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            for item in menu.items {
                if item.keyEquivalent == key, item.keyEquivalentModifierMask == modifiers(key) { return item }
                if let found = item.submenu.flatMap({ find(key, in: $0) }) { return found }
            }
            return nil
        }
        func state(_ key: String) -> String { find(key, in: menu).map { "\($0.title), \($0.isEnabled ? "enabled" : "disabled")" } ?? "missing" }
        func press(_ code: UInt16, _ character: String) -> Bool {
            key(code, character, modifiers(character), in: window).map { menu.performKeyEquivalent(with: $0) } ?? false
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(500)) }

        model.section = .mail
        await settle()
        // The first press of the day: nobody has opened a menu yet, and opening is what makes it look at the model.
        let isReady = press(19, "2")
        check("menu: ⌥⌘2 works before any menu is opened", await wait(seconds: 2) { model.section == .calendar } && isReady)
        model.section = .mail
        await settle()
        let expected = [("n", "New Message"), ("r", "Refresh"), ("1", "Mail"), ("2", "Calendar")]
        for (key, title) in expected { check("menu: ⌘\(key.uppercased()) in the mail", state(key) == "\(title), enabled", state(key)) }
        let opens = press(19, "2")
        check("menu: ⌥⌘2 opens the calendar", await wait(seconds: 2) { model.section == .calendar } && opens)
        await settle()
        check("menu: ⌘N in the calendar", state("n") == "New Event, enabled", state("n"))
        let creates = press(45, "n")
        check("menu: ⌘N makes an event", await wait(seconds: 2) { calendar.editor.form?.isNew == true } && creates)
        calendar.editor.cancelForm()
        _ = await wait(seconds: 3) { window.attachedSheet == nil }
        await settle()
        let synced = calendar.lastSyncedAt
        let refreshes = press(15, "r")
        check("menu: ⌘R refreshes", await wait(seconds: 5) { calendar.lastSyncedAt != synced } && refreshes)
        let returns = press(18, "1")
        check("menu: ⌥⌘1 opens the mail", await wait(seconds: 2) { model.section == .mail } && returns)
        await settle()
        let writes = press(45, "n")
        check("menu: ⌘N in the mail writes a message", await wait(seconds: 3) { model.session?.composers.isEmpty == false } && writes && calendar.editor.form == nil)
        await model.session?.composers.closeAll()
    }

    /// Moving between calendars, which edits can be taken back, and what "All Events" is offered for.
    private static func calendarTransfers(model: AppModel, calendar: CalendarModel) async {
        let editor = calendar.editor, realAsk = editor.ask
        defer { editor.ask = realAsk }
        guard let window = mainWindow, let backend = model.environment.fakeConnector?.mailboxes.first?.calendar,
              let own = calendar.calendars.first(where: \.isPrimary), let team = calendar.calendars.first(where: { $0.name == "Product team" }), team.canEdit else {
            return check("calendar: moving between calendars", false, "no two calendars to edit")
        }
        calendar.showToday()
        calendar.mode = .week
        _ = await wait(seconds: 5) { calendar.occurrences.contains { $0.title == "Team standup" } }
        func found(_ title: String) -> [EventOccurrence] { calendar.occurrences.filter { $0.title == title } }
        func closed() async { _ = await wait(seconds: 3) { window.attachedSheet == nil } }
        var asked: [Question] = []
        editor.ask = { asked.append($0); return 0 }

        // A field and the calendar in one go.
        guard let dentist = found("Dentist").first else { return check("calendar: moving between calendars", false, "no event") }
        await editor.edit(dentist)
        editor.form?.title = "Debug dentist"
        editor.form?.calendar = team.id
        await editor.save()
        let moved = await wait(seconds: 3) { found("Debug dentist").first?.calendar == team.id && found("Dentist").isEmpty }
        check("calendar: an edit and a move to another calendar", moved && editor.form == nil && editor.toast?.text == "Event updated and moved", editor.form?.problem ?? "")
        await closed()
        let sent = await waitFor(seconds: 5) { await backend.writes.contains { if case .move = $0.action { true } else { false } } }
        check("calendar: the move is sent", sent)
        await editor.undo()
        let back = await wait(seconds: 3) { found("Dentist").first?.calendar == own.id && found("Debug dentist").isEmpty }
        check("calendar: one undo takes both back", back)

        // A series: no question, all of it goes.
        if let standup = found("Team standup").first {
            let count = found("Team standup").count
            asked = []
            await editor.edit(standup)
            editor.form?.calendar = team.id
            try? await Task.sleep(for: .milliseconds(500))
            snapshotWindows(named: "calendar-editor-move-series")
            await editor.save()
            let all = await wait(seconds: 3) { found("Team standup").count == count && found("Team standup").allSatisfy { $0.calendar == team.id } }
            check("calendar: a series moves whole and without a question", all && asked.isEmpty, "\(found("Team standup").count) of \(count), \(asked.count) questions")
            await closed()
            await editor.undo()
            check("calendar: undo returns the series", await wait(seconds: 3) { found("Team standup").count == count && found("Team standup").allSatisfy { $0.calendar == own.id } })
        } else { check("calendar: a series moves whole and without a question", false, "no series") }

        // Someone else's event: there is nothing to edit, and it does not follow the mouse.
        if let pricing = found("Pricing sync").first {
            let kept = await backend.events(in: RemoteCalendarID(own.name)).first { $0.id.rawValue == "pricing" }
            await editor.edit(pricing)
            let refusesEdit = editor.form == nil && editor.notice == CalendarEditor.notOrganizer
            editor.move(pricing, days: 1)
            let refusesDrag = editor.drag == nil
            await editor.drop()
            try? await Task.sleep(for: .milliseconds(500))
            snapshotWindows(named: "calendar-not-organizer")
            check("calendar: someone else's event opens read-only", refusesEdit && refusesDrag && found("Pricing sync").first == pricing,
                  "edit refused=\(refusesEdit) drag refused=\(refusesDrag)")
            check("calendar: nothing is sent about someone else's event", await backend.events(in: RemoteCalendarID(own.name)).first { $0.id.rawValue == "pricing" } == kept)
            check("calendar: what the owner is to an event", calendar.knownRole(of: pricing)?.isInvited == true
                  && found("Dentist").first.flatMap(calendar.knownRole)?.isOrganizedHere == true
                  && found("1:1 with Jonas").first.map { calendar.knownRole(of: $0)?.isInvited == false } ?? true)
        } else { check("calendar: someone else's event opens read-only", false, "no event") }

        // Two edits, the second refused.
        if let lunch = found("Lunch with Sam").first, let focus = found("Focus: quarterly plan").first {
            editor.move(lunch, days: 0, minutes: 60)
            await editor.drop()
            _ = await wait(seconds: 3) { found("Lunch with Sam").first?.start == lunch.start.addingTimeInterval(3600) }
            let count = await backend.writes.count
            // The first one has to be with the server before the refusals begin.
            _ = await waitFor(seconds: 3) { await backend.writes.count > count }
            await backend.failWrites(with: BackendError.server(status: 403, message: "No."))
            editor.move(focus, days: 0, minutes: 60)
            await editor.drop()
            let failed = await wait(seconds: 5) { calendar.statuses.values.contains { $0.lastWriteFailure != nil } }
            _ = await wait(seconds: 3) { found("Focus: quarterly plan").first?.start == focus.start }
            await backend.failWrites(with: nil)
            check("calendar: a refused edit hides its own Undo", failed && editor.toast == nil)
            for account in calendar.statuses.keys { calendar.dismissWriteFailure(of: account) }
            await editor.undo()
            let undone = await wait(seconds: 3) { found("Lunch with Sam").first?.start == lunch.start }
            check("calendar: an earlier edit is still undone after a refusal", undone && found("Focus: quarterly plan").first?.start == focus.start)
        } else { check("calendar: an earlier edit is still undone after a refusal", false, "no events") }

        // The standup starts on a Monday; Wednesday's was moved to another hour on its own.
        let standups = found("Team standup").sorted { $0.start < $1.start }
        func offered(_ occurrence: EventOccurrence, _ repeats: EventRepeat) async -> [RecurrenceScope] {
            await editor.edit(occurrence)
            defer { editor.cancelForm() }
            editor.form?.repeats = repeats
            return editor.form?.scopes ?? []
        }
        func weekday(_ occurrence: EventOccurrence) -> Int { calendar.calendar.component(.weekday, from: occurrence.start) }
        if let monday = standups.first(where: { weekday($0) == 2 }), let exception = standups.first(where: { weekday($0) == 4 }) {
            let details = try? await calendar.store.eventDetails(exception.event).fetch()
            let results = [await offered(monday, .weekly), await offered(exception, .weekly), await offered(exception, .daily), await offered(exception, .weekdays)]
            check("calendar: All Events is offered where the series can take the rule",
                  details?.isException == true && results == [[.following, .all], [.following], [.following, .all], [.this, .following, .all]], "\(results)")
        } else { check("calendar: All Events is offered where the series can take the rule", false, "no standups") }
        await closed()

        // Friday's place is empty; Tuesday's standup goes to Saturday, and a new rule would count from Tuesday.
        if let tuesday = standups.first(where: { weekday($0) == 3 }) {
            editor.ask = { _ in 0 }
            editor.move(tuesday, days: 4)
            await editor.drop()
            _ = await wait(seconds: 3) { found("Team standup").contains { weekday($0) == 7 } }
            if let moved = found("Team standup").first(where: { weekday($0) == 7 }) {
                await editor.edit(moved)
                let before = editor.form?.newSeriesDay
                editor.form?.repeats = .weekly
                check("calendar: the editor says which day a new series goes by",
                      before == nil && editor.form?.newSeriesDay == calendar.calendar.startOfDay(for: tuesday.start), "\(editor.form?.newSeriesDay.map { "\($0)" } ?? "-")")
                try? await Task.sleep(for: .milliseconds(500))
                snapshotWindows(named: "calendar-editor-new-series")
                editor.cancelForm()
                await closed()
            } else { check("calendar: the editor says which day a new series goes by", false, "not moved") }
            await editor.undo()
            _ = await wait(seconds: 3) { !found("Team standup").contains { weekday($0) == 7 } }
            editor.ask = { asked.append($0); return 0 }
        }

        // An invitation to one occurrence of a series that is somewhere else.
        let day = calendar.days[5]
        let start = calendar.calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        await backend.put(RemoteEvent(id: .init("debug-lone"), title: "Debug lone", time: .timed(start: start, end: start.addingTimeInterval(3600), timeZone: calendar.zone.identifier),
                                      masterID: .init("debug-elsewhere"), originalStart: .instant(start)), in: RemoteCalendarID(own.name))
        calendar.refresh()
        _ = await wait(seconds: 5) { !found("Debug lone").isEmpty }
        if let lone = found("Debug lone").first {
            asked = []
            await editor.edit(lone)
            let scopes = editor.form?.scopes
            editor.cancelForm()
            await editor.delete(lone)
            check("calendar: a lone occurrence asks nothing about its series", await wait(seconds: 3) { found("Debug lone").isEmpty } && scopes == [.this] && asked.isEmpty)
        } else { check("calendar: a lone occurrence asks nothing about its series", false, "no event") }
        await closed()
    }

    /// Drags as the views report them, without the mouse: between the strip and the hours, and near the edges.
    private static func calendarDragging(calendar: CalendarModel) async {
        let editor = calendar.editor, mouse = editor.mouse
        // A window behind the others would get its frames late.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "self-check")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        calendar.showToday()
        calendar.mode = .week
        try? await Task.sleep(for: .milliseconds(800))
        guard let scroll = mouse.scrollView, mouse.layout.hours.height > 100 else {
            return check("calendar: drags in the grid", false, "no layout")
        }
        let zone = calendar.zone
        func offset() -> CGFloat { scroll.contentView.bounds.minY }
        func x(_ column: Int) -> CGFloat {
            let hours = mouse.layout.hours
            return hours.minX + mouse.layout.gutter + (hours.width - mouse.layout.gutter) / 7 * (CGFloat(column) + 0.5)
        }
        func place(_ column: Int, _ hour: Double) -> CGPoint {
            CGPoint(x: x(column), y: mouse.layout.hours.minY + mouse.layout.inset + CGFloat(hour) * mouse.layout.hourHeight - offset())
        }
        func strip(_ column: Int) -> CGPoint { CGPoint(x: x(column), y: mouse.layout.hours.minY - 12) }
        func found(_ title: String) -> EventOccurrence? { calendar.occurrences.first { $0.title == title } }
        func at(_ hour: Int, _ column: Int) -> Date { calendar.calendar.date(bySettingHour: hour, minute: 0, second: 0, of: calendar.days[column]) ?? Date() }
        func settle() async { try? await Task.sleep(for: .milliseconds(400)) }

        editor.newAllDayEvent(on: calendar.days[2])
        editor.form?.title = "Debug bar"
        await editor.save()
        _ = await wait(seconds: 3) { found("Debug bar") != nil && mainWindow?.attachedSheet == nil }
        await settle()
        if let bar = found("Debug bar") {
            mouse.update(.bar(bar), from: strip(2), to: place(4, 12.1))
            await settle()
            snapshotWindows(named: "calendar-bar-to-hours")
            await snapshotDark(named: "calendar-bar-to-hours-dark")
            let preview = editor.preview
            check("calendar: a bar over the hours shows an hour", preview?.isAllDay == false && preview?.start == at(12, 4) && preview?.end == at(13, 4))
            _ = editor.cancelDrag()
            await mouse.end()
            check("calendar: Esc leaves the bar all-day", editor.drag == nil && found("Debug bar") == bar)
            mouse.update(.bar(bar), from: strip(2), to: place(4, 12.1))
            await mouse.end()
            let timed = await wait(seconds: 3) { found("Debug bar")?.time == .timed(start: at(12, 4), end: at(13, 4), timeZone: zone.identifier) }
            check("calendar: a bar dropped on the hours lasts an hour", timed)
            await settle()
        } else { check("calendar: a bar dropped on the hours lasts an hour", false, "no bar") }
        if let event = found("Debug bar"), !event.isAllDay {
            mouse.update(.block(event, on: calendar.days[4], lowerEdge: .infinity), from: place(4, 12.5), to: strip(1))
            await settle()
            snapshotWindows(named: "calendar-event-to-strip")
            check("calendar: an event over the strip shows a day", editor.preview?.isAllDay == true)
            await mouse.end()
            let day = CalendarDay(calendar.days[1], in: zone)
            check("calendar: an event dropped on the strip takes the day", await wait(seconds: 3) { found("Debug bar")?.time == .allDay(start: day, end: day.adding(days: 1)) })
        } else { check("calendar: an event dropped on the strip takes the day", false, "no event") }
        if let bar = found("Debug bar") { await editor.delete(bar) }

        // Near the edges: the hours run, and the time under the mouse with them.
        if let holidays = calendar.calendars.first(where: { !$0.canEdit }) {
            var locked = found("Focus: quarterly plan")
            locked?.calendar = holidays.id
            if let locked {
                mouse.update(.block(locked, on: calendar.days[3], lowerEdge: .infinity), from: place(3, 11), to: strip(3))
                check("calendar: a read-only event does not go to the strip", editor.drag == nil)
                await mouse.end()
            }
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 7 * mouse.layout.hourHeight))
        await settle()
        let hours = mouse.layout.hours, before = offset()
        mouse.update(.draw(on: calendar.days[5]), from: CGPoint(x: x(5), y: hours.midY), to: CGPoint(x: x(5), y: hours.maxY - 6))
        let drawn = editor.preview
        try? await Task.sleep(for: .milliseconds(900))
        check("calendar: drawing near the bottom scrolls the hours", offset() > before + 40 && editor.preview?.start == drawn?.start && (editor.preview?.end ?? .distantPast) > (drawn?.end ?? .distantFuture),
              "\(Int(before)) → \(Int(offset()))")
        _ = editor.cancelDrag()
        let stopped = offset()
        await settle()
        check("calendar: Esc stops the scrolling", abs(offset() - stopped) <= 12)
        await mouse.end()
        if let focus = found("Focus: quarterly plan") {
            let day = calendar.days[3], from = offset()
            mouse.update(.block(focus, on: day, lowerEdge: .infinity), from: place(3, 11), to: CGPoint(x: x(3), y: hours.minY + 4))
            let start = editor.preview?.start
            try? await Task.sleep(for: .milliseconds(900))
            check("calendar: moving near the top scrolls the hours", offset() < from - 40 && (editor.preview?.start ?? .distantFuture) < (start ?? .distantPast), "\(Int(from)) → \(Int(offset()))")
            _ = editor.cancelDrag()
            await mouse.end()
            let resized = offset()
            // The lower edge is wherever the drag began.
            mouse.update(.block(focus, on: day, lowerEdge: 0), from: place(3, 11.95), to: CGPoint(x: x(3), y: hours.maxY + 20))
            let end = editor.preview?.end
            try? await Task.sleep(for: .milliseconds(900))
            check("calendar: resizing past the bottom scrolls the hours", offset() > resized + 40 && editor.preview?.start == focus.start && (editor.preview?.end ?? .distantPast) > (end ?? .distantFuture))
            _ = editor.cancelDrag()
            await mouse.end()
        } else { check("calendar: moving near the top scrolls the hours", false, "no event") }
    }

    /// Makes a window say it is key and its app active while neither is.
    @MainActor
    private struct KeyStatus {
        private var replaced: [(method: Method, old: IMP)] = []

        init(of window: NSWindow) {
            for (object, selector) in [(window as NSObject, #selector(getter: NSWindow.isKeyWindow)), (window, #selector(getter: NSWindow.isMainWindow)),
                                       (NSApp!, #selector(getter: NSApplication.isActive))] {
                guard let method = class_getInstanceMethod(Swift.type(of: object), selector) else { continue }
                let original = method_getImplementation(method), target = selector == #selector(getter: NSApplication.isActive) ? nil : window
                let block: @convention(block) (AnyObject) -> Bool = { object in
                    if target == nil || object === target { return true }
                    return unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
                }
                replaced.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
            }
        }

        func restore() { for item in replaced { method_setImplementation(item.method, item.old) } }
    }

    /// The same with the mouse: real events sent to the window at places of the hour grid and the month.
    private static func calendarMouse(calendar: CalendarModel) async {
        let editor = calendar.editor
        guard let window = mainWindow else { return check("calendar: mouse", false) }
        let realAsk = editor.ask
        editor.ask = { _ in 0 }
        defer { editor.ask = realAsk }
        // A window in the background does not take a drag, and coming forward would take the keyboard from whoever is
        // at the Mac. So the window only says that it has the keyboard, for as long as the checks last.
        let status = KeyStatus(of: window)
        defer { status.restore() }
        guard window.isKeyWindow else { return log("calendar: the mouse not checked, the window is not key") }
        calendar.showToday()
        calendar.mode = .week
        try? await Task.sleep(for: .milliseconds(800))
        func scrollView(_ view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            if let scroll = view as? NSScrollView, let height = scroll.documentView?.frame.height, abs(height - (52 * 24 + 16)) < 2 { return scroll }
            return view.subviews.lazy.compactMap { scrollView($0) }.first
        }
        guard var document = scrollView(window.contentView)?.documentView else { return check("calendar: mouse", false, "no grid") }
        // The hours at a known place: a drag that ends near an edge would scroll them.
        document.enclosingScrollView?.contentView.scroll(to: NSPoint(x: 0, y: 8 * 52))
        try? await Task.sleep(for: .milliseconds(200))
        func point(_ column: Int, _ hour: Double, _ share: CGFloat = 0.5) -> NSPoint {
            let width = (document.frame.width - 58) / 7
            let y = 8 + CGFloat(hour) * 52
            return document.convert(NSPoint(x: 58 + width * (CGFloat(column) + share), y: document.isFlipped ? y : document.frame.height - y), to: nil)
        }
        func send(_ type: NSEvent.EventType, _ point: NSPoint, _ count: Int = 1) async {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                                                 pressure: type == .leftMouseUp ? 0 : 1) else { return }
            window.sendEvent(event)
            try? await Task.sleep(for: .milliseconds(40))
        }
        func drag(_ from: NSPoint, _ to: NSPoint, midway: () async -> Void = {}) async {
            await send(.leftMouseDown, from)
            for step in 1...8 {
                let share = CGFloat(step) / 8
                await send(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * share, y: from.y + (to.y - from.y) * share))
            }
            await midway()
            await send(.leftMouseUp, to)
            try? await Task.sleep(for: .milliseconds(700))
        }
        func hour(_ date: Date?) -> Double {
            guard let date else { return -1 }
            let parts = calendar.calendar.dateComponents([.hour, .minute], from: date)
            return Double(parts.hour ?? 0) + Double(parts.minute ?? 0) / 60
        }
        func column(_ date: Date?) -> Int { date.flatMap { date in calendar.days.lastIndex { $0 <= date } } ?? -1 }
        func close() async {
            editor.cancelForm()
            _ = await wait(seconds: 3) { window.attachedSheet == nil }
            try? await Task.sleep(for: .milliseconds(300))
        }

        // Held near the bottom, and Esc before the button is released.
        if let dentist = calendar.occurrences.first(where: { $0.title == "Dentist" }), let scroll = document.enclosingScrollView {
            // A tall window shows nearly the whole day: leave something to scroll.
            let room = document.bounds.height - scroll.contentView.bounds.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, min(8 * 52, room - 120))))
            try? await Task.sleep(for: .milliseconds(200))
            let from = point(column(dentist.start), 16.7), before = scroll.contentView.bounds.minY
            let edge = scroll.convert(scroll.bounds, to: nil).minY + 8
            await send(.leftMouseDown, from)
            for step in 1...6 { await send(.leftMouseDragged, NSPoint(x: from.x, y: from.y + (edge - from.y) * CGFloat(step) / 6)) }
            try? await Task.sleep(for: .milliseconds(1000))
            let after = scroll.contentView.bounds.minY, later = editor.preview?.start ?? .distantPast
            let cancels = key(53, "\u{1b}", in: window).map { calendar.handleKey($0, in: window) } ?? false
            await send(.leftMouseDragged, NSPoint(x: from.x, y: edge + 20))
            await send(.leftMouseUp, NSPoint(x: from.x, y: edge + 20))
            try? await Task.sleep(for: .milliseconds(500))
            check("calendar: the mouse held near the bottom scrolls the hours", after > before + 40 && later > dentist.start, "\(Int(before)) → \(Int(after))")
            check("calendar: Esc under the mouse leaves the event", cancels && editor.drag == nil && calendar.occurrences.contains(dentist))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 8 * 52))
            try? await Task.sleep(for: .milliseconds(200))
        } else { check("calendar: the mouse held near the bottom scrolls the hours", false, "no event") }

        for count in 1...2 { await send(.leftMouseDown, point(5, 12.1), count); await send(.leftMouseUp, point(5, 12.1), count) }
        _ = await wait(seconds: 2) { editor.form != nil }
        check("calendar: a double click makes an hour", column(editor.form?.start) == 5 && hour(editor.form?.start) == 12 && hour(editor.form?.end) == 13,
              "\(column(editor.form?.start)) \(hour(editor.form?.start))")
        await close()

        await drag(point(5, 13.1), point(5, 14.9))
        check("calendar: a drag draws an event", column(editor.form?.start) == 5 && hour(editor.form?.start) == 13 && hour(editor.form?.end) == 15,
              "\(hour(editor.form?.start))–\(hour(editor.form?.end))")
        editor.form?.title = "Mouse event"
        try? await Task.sleep(for: .milliseconds(300))
        await editor.save()
        _ = await wait(seconds: 3) { window.attachedSheet == nil && calendar.occurrences.contains { $0.title == "Mouse event" } }
        try? await Task.sleep(for: .milliseconds(400))
        func event() -> EventOccurrence? { calendar.occurrences.first { $0.title == "Mouse event" } }

        await drag(point(5, 13.5), point(6, 11.5)) { snapshotWindows(named: "calendar-mouse-drag") }
        check("calendar: the mouse moves an event to another day", column(event()?.start) == 6 && hour(event()?.start) == 11 && hour(event()?.end) == 13,
              "\(column(event()?.start)) \(hour(event()?.start))–\(hour(event()?.end))")
        check("calendar: a drag does not open the card", calendar.selection == nil)
        await drag(point(6, 12.94), point(6, 13.94))
        check("calendar: the lower edge changes the length", hour(event()?.start) == 11 && hour(event()?.end) == 14, "\(hour(event()?.start))–\(hour(event()?.end))")
        await send(.leftMouseDown, point(6, 12)); await send(.leftMouseUp, point(6, 12))
        let opened = await wait(seconds: 2) { calendar.selectedOccurrence?.title == "Mouse event" }
        check("calendar: a click still opens the card", opened)
        // The card is a window of its own: the key goes to whichever window has the keyboard.
        try? await Task.sleep(for: .milliseconds(600))
        if let target = NSApp.keyWindow, let enter = key(36, "\r", in: target) {
            NSApp.postEvent(enter, atStart: false)
        } else if let card = window.childWindows?.first(where: \.isVisible), let enter = key(36, "\r", in: card) {
            // No window has the keyboard: straight to where the key would come.
            _ = calendar.handleKey(enter, in: card)
        }
        let edits = await wait(seconds: 3) { editor.form?.title == "Mouse event" }
        check("calendar: ⏎ works on a card opened with the mouse", edits, NSApp.keyWindow == nil ? "handed to the card, no window is key" : "")
        await close()
        calendar.selection = nil
        try? await Task.sleep(for: .milliseconds(500))

        // The month: cells are a seventh of the width and a sixth of the height under the row of weekdays.
        calendar.mode = .month
        try? await Task.sleep(for: .milliseconds(800))
        guard let content = window.contentView, let first = calendar.days.first, let start = event()?.start else { return }
        let index = calendar.calendar.dateComponents([.day], from: first, to: calendar.calendar.startOfDay(for: start)).day ?? 0
        let left = window.frame.width - document.frame.width, top: CGFloat = 52 + 1 + 26 + 1
        let cell = CGSize(width: document.frame.width / 7, height: (content.frame.height - top) / 6)
        func place(_ index: Int, _ depth: CGFloat) -> NSPoint {
            NSPoint(x: left + cell.width * (CGFloat(index % 7) + 0.5), y: content.frame.height - top - cell.height * CGFloat(index / 7) - depth)
        }
        let line = calendar.occurrences(on: calendar.days[index]).firstIndex { $0.title == "Mouse event" } ?? 0
        await drag(place(index, 28 + 10 + 19 * CGFloat(line)), place(index - 7, 60)) {
            snapshotWindows(named: "calendar-month-drag")
            await snapshotDark(named: "calendar-month-drag-dark")
        }
        let week = calendar.calendar.date(byAdding: .day, value: -7, to: start)
        check("calendar: a drag in the month keeps the hour", event()?.start == week, "\(event().map { "\($0.start)" } ?? "-")")
        for count in 1...2 { await send(.leftMouseDown, place(index, cell.height - 8), count); await send(.leftMouseUp, place(index, cell.height - 8), count) }
        _ = await wait(seconds: 2) { editor.form != nil }
        check("calendar: a double click in the month makes an all-day event",
              editor.form?.isAllDay == true && editor.form?.time.firstDay == CalendarDay(calendar.days[index], in: calendar.zone))
        try? await Task.sleep(for: .milliseconds(400))
        snapshotWindows(named: "calendar-editor-all-day")
        editor.form?.title = "Mouse day"
        await editor.save()
        _ = await wait(seconds: 3) { window.attachedSheet == nil }

        // The strip of all-day events: its last row ends 5 above the grid.
        calendar.show(calendar.days[index], mode: .week)
        try? await Task.sleep(for: .milliseconds(800))
        if let scroll = scrollView(window.contentView), let bar = calendar.occurrences.first(where: { $0.title == "Mouse day" }) {
            let frame = scroll.convert(scroll.bounds, to: nil), width = (frame.width - 58) / 7
            let from = column(bar.start), to = from == 0 ? 1 : from - 1
            // The first row: under the header, its line and the day titles.
            let depth = window.frame.height - (52 + 1 + 40 + 11)
            await drag(NSPoint(x: frame.minX + 58 + width * (CGFloat(from) + 0.5), y: depth), NSPoint(x: frame.minX + 58 + width * (CGFloat(to) + 0.5), y: depth)) {
                snapshotWindows(named: "calendar-all-day-drag")
            }
            let now = calendar.occurrences.first { $0.title == "Mouse day" }
            check("calendar: an all-day bar moves between days", column(now?.start) == to && now?.isAllDay == true, "\(from) → \(column(now?.start))")
            // Down to the hours, and up again. The grid is a new one since the month.
            document = scroll.documentView ?? document
            func strip(_ column: Int) -> NSPoint { NSPoint(x: frame.minX + 58 + width * (CGFloat(column) + 0.5), y: depth) }
            try? await Task.sleep(for: .milliseconds(400))
            await drag(strip(to), point(from, 12.1)) { snapshotWindows(named: "calendar-mouse-bar-to-hours") }
            func day() -> EventOccurrence? { calendar.occurrences.first { $0.title == "Mouse day" } }
            check("calendar: the mouse takes a bar to the hours", day()?.isAllDay == false && column(day()?.start) == from && hour(day()?.start) == 12 && hour(day()?.end) == 13,
                  "\(column(day()?.start)) \(hour(day()?.start))–\(hour(day()?.end))")
            await drag(point(from, 12.5), strip(to))
            check("calendar: the mouse takes an event to the strip", day()?.isAllDay == true && column(day()?.start) == to)
        } else { check("calendar: an all-day bar moves between days", false, "no bar") }
        calendar.showToday()
    }

    /// `wait` for a condition that has to be asked of an actor.
    static func waitFor(seconds: Double, _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }

    static func wait(seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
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

    static func snapshotWindows(named name: String) {
        for (index, window) in NSApp.windows.enumerated() where window.isVisible {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = outputFolder.appendingPathComponent("snapshot-\(name)-\(index).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            log("snapshot \(url.path)")
        }
    }

    /// The same moment in the dark theme, then back to the light one.
    static func snapshotDark(named name: String) async {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        try? await Task.sleep(for: .milliseconds(500))
        snapshotWindows(named: name)
        NSApp.appearance = NSAppearance(named: .aqua)
        try? await Task.sleep(for: .milliseconds(200))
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

    static func log(_ line: String) {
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
