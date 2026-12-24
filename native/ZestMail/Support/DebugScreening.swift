#if DEBUG
import AppKit
import SwiftUI
import ZestCore
import ZestDesktop
import ZestEngine
import ZestStore

// `-debug-screening`: blocking, muting, the Screener and notifications by sender, in the real window. Meant for the demo:
// with `-fake` labels and filters on the server, with `-fake-folders` folders and none.
extension DebugSupport {
    static func screeningScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session,
              let fake = model.environment.fakeConnector?.mailboxes.first, let center = model.environment.notifications as? FakeNotificationCenter else {
            return check("screening: demo", false)
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        model.section = .mail
        check("screening: the demo is loaded", await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil })
        let scene = ScreeningScene(model: model, session: session, fake: fake, center: center)
        await scene.blocking()
        await scene.muting()
        await scene.screener()
        await scene.notifications()
        await scene.settings()
        log("DONE")
    }
}

@MainActor
private struct ScreeningScene {
    typealias Debug = DebugSupport
    let model: AppModel
    let session: MailSession
    let fake: FakeConnector.Mailbox
    let center: FakeNotificationCenter

    private let spammer = EmailAddress(name: "Daily Offers", email: "offers@spam.example")
    private let writer = EmailAddress(name: "Nina Newcomer", email: "nina@newcomer.example")
    private let list = EmailAddress(name: "Weekly Digest", email: "digest@lists.example")
    private let group = EmailAddress(name: "Team", email: "team@example.org")

    private var screening: ScreeningModel { session.screening }
    private func isListed(_ subject: String) -> Bool { session.messageList.rows.contains { $0.subject == subject } }
    private func isPosted(_ subject: String) -> Bool { center.posted.contains { $0.subtitle == subject } }
    private func id(_ role: MailboxRole) -> MailboxID? { session.sidebar.roleNodes.first { $0.role == role }?.id }

    @discardableResult
    private func deliver(_ subject: String, from sender: EmailAddress, replyingTo parent: RemoteMessageID? = nil, recipients: [EmailAddress]? = nil,
                         headerLines: [String] = []) async -> RemoteMessageID? {
        do {
            return try await fake.backend.deliver(from: sender, subject: subject, text: "Hello from \(sender.displayName).", date: Date(), replyingTo: parent,
                                                  recipients: recipients, headerLines: headerLines)
        } catch {
            Debug.check("deliver \(subject)", false, "\(error)")
            return nil
        }
    }

    private func isOnServer(_ subject: String, _ role: MailboxRole) async -> Bool {
        guard let mailbox = await fake.backend.mailboxID(for: role) else { return false }
        return await fake.backend.headers(in: mailbox).contains { $0.subject == subject }
    }

    private func press(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
        guard let window = Debug.mainWindow, let event = Debug.key(code, characters, modifiers, in: window) else { return }
        window.makeFirstResponder(nil)
        if !session.handleKey(event, in: window) { Debug.log("key \(characters) was not handled") }
    }

    private func open(_ role: MailboxRole) async {
        session.search.clear()
        session.selectedMailboxID = id(role)
        _ = await Debug.wait(seconds: 10) { session.messageList.state == .loaded && !session.messageList.isOpening }
        await Debug.pause()
    }

    private func arrived(_ subject: String) async -> Bool { await Debug.wait(seconds: 20) { isListed(subject) } }

    // MARK: - Steps

    func blocking() async {
        await open(.inbox)
        await deliver("Debug offer 1", from: spammer)
        await deliver("Debug offer 2", from: spammer)
        let here = await arrived("Debug offer 2")
        guard let key = session.senderKey(spammer) else { return Debug.check("block: a sender", false) }
        session.askToBlock([key])
        let asks = await Debug.wait(seconds: 5) { screening.question == .cleanUp([key], messages: 2) }
        await Debug.pause()
        Debug.snapshotWindows(named: "block-question")
        Debug.check("block: asks about the mail in Inbox", here && asks)
        screening.question = nil
        await Debug.pause()

        session.block([key], cleaning: true)
        let gone = await Debug.wait(seconds: 5) { !isListed("Debug offer 1") && !isListed("Debug offer 2") && session.actionToast?.canUndo == true }
        await Debug.pause()
        Debug.snapshotWindows(named: "block-done")
        let trashed = await Debug.waitFor(seconds: 10) { await isOnServer("Debug offer 1", .trash) }
        Debug.check("block: Inbox is cleaned up, on the server too", gone && trashed, session.actionToast?.text ?? "-")

        let posted = center.posted.count
        await deliver("Debug offer 3", from: spammer)
        let moved = await Debug.waitFor(seconds: 10) { await isOnServer("Debug offer 3", .trash) }
        Debug.check("block: new mail goes to Trash in silence", moved && !isListed("Debug offer 3") && center.posted.count == posted)

        if let filters = fake.filters {
            let made = await Debug.waitFor(seconds: 5) { await filters.filters() == [.init(sender: key, place: .trash)] }
            Debug.check("block: there is a filter on the server", made && screening.blocksOnServer)
        } else {
            Debug.check("block: the server has no filters, and none are offered", !screening.blocksOnServer)
        }
        press(6, "z", .command)
        let back = await Debug.wait(seconds: 5) { isListed("Debug offer 1") && isListed("Debug offer 2") && screening.policy.rules.isEmpty }
        var unfiltered = true
        if let filters = fake.filters { unfiltered = await Debug.waitFor(seconds: 5) { await filters.filters().isEmpty } }
        Debug.check("block: ⌘Z takes all of it back", back && unfiltered, "back=\(back) filters=\(unfiltered)")
        session.block([key], cleaning: true)
        _ = await Debug.wait(seconds: 5) { !isListed("Debug offer 1") }
        Debug.check("block: no domain for public mail and for the user's own",
                    session.domainKey(EmailAddress(email: "a@gmail.com")) == nil && session.domainKey(EmailAddress(email: "a@" + (session.email.split(separator: "@").last ?? ""))) == nil
                        && session.domainKey(spammer)?.title == "spam.example" && session.senderKey(EmailAddress(email: session.email)) == nil)
    }

    /// In folders a message gets a new id on the server when it moves.
    private func remoteID(of subject: String) async -> RemoteMessageID? {
        for role in [MailboxRole.inbox, .archive, .all] {
            guard let mailbox = await fake.backend.mailboxID(for: role) else { continue }
            if let found = await fake.backend.headers(in: mailbox).first(where: { $0.subject == subject }) { return found.id }
        }
        return nil
    }

    func muting() async {
        await open(.inbox)
        let everybody = [EmailAddress(email: session.email), group]
        await deliver("Debug thread", from: writer, recipients: everybody)
        let here = await arrived("Debug thread")
        guard let row = session.messageList.rows.first(where: { $0.subject == "Debug thread" }) else { return Debug.check("mute: a conversation", false) }
        session.selectedMessageID = row.id
        _ = await Debug.wait(seconds: 10) { session.reader.header?.id == row.id }
        await Debug.pause()
        press(46, "m")
        let gone = await Debug.wait(seconds: 5) { !isListed("Debug thread") && session.isMuted(row) && session.actionToast?.text == "Conversation muted" }
        Debug.check("mute: M archives the conversation", here && gone, session.actionToast?.text ?? "-")
        let posted = center.posted.count
        let left = await Debug.waitFor(seconds: 10) { await !isOnServer("Debug thread", .inbox) }
        await deliver("Re: Debug thread", from: writer, replyingTo: await remoteID(of: "Debug thread"), recipients: everybody)
        await open(session.capabilities.containerKind == .labels ? .all : .archive)
        let archived = await arrived("Re: Debug thread")
        await Debug.pause()
        Debug.snapshotWindows(named: "mute-archive")
        let inInbox = await isOnServer("Re: Debug thread", .inbox)
        Debug.check("mute: a reply is archived in silence", left && archived && !inInbox && center.posted.count == posted)

        await open(.inbox)
        await deliver("Debug to you alone", from: writer, replyingTo: await remoteID(of: "Re: Debug thread"))
        let woken = await arrived("Debug to you alone")
        let unmuted = await Debug.wait(seconds: 5) { !session.isMuted(row) }
        Debug.check("mute: a message to the user alone ends it", woken && unmuted, "inInbox=\(woken) unmuted=\(unmuted)")
    }

    func screener() async {
        await open(.inbox)
        // The server's counters are reread at most every 15 s, so they are given the time to settle, before and after.
        try? await Task.sleep(for: .seconds(17))
        let before = session.messageList.rows.map(\.id), unread = model.unread(in: session)
        session.setScreening(true)
        let isOn = await Debug.wait(seconds: 5) { screening.policy.isScreening }
        await Debug.pause()
        Debug.check("screener: turning it on hides nothing", isOn && session.messageList.rows.map(\.id) == before && screening.waiting.isEmpty)

        let stranger = EmailAddress(name: "Sam Stranger", email: "sam@stranger.example"), other = EmailAddress(name: "Pat Sales", email: "pat@sales.example")
        let posted = center.posted.count
        await deliver("Debug hello", from: stranger)
        await deliver("Debug hello again", from: stranger)
        await deliver("Debug pitch", from: other)
        await deliver("Debug digest", from: list, headerLines: FakeMessage.listHeader(id: "digest.lists.example", links: ["https://lists.example/u"], oneClick: true))
        await deliver("Debug known", from: writer)
        let known = await arrived("Debug known")
        let waiting = await Debug.wait(seconds: 20) { screening.waiting.count == 3 }
        let started = ContinuousClock.now
        _ = await Debug.wait(seconds: 25) { model.unread(in: session) == unread + 1 }
        try? await Task.sleep(for: .seconds(1))
        let count = model.unread(in: session)
        Debug.log("screener: the unread count settled in \(ContinuousClock.now - started)")
        Debug.check("screener: new senders wait, once each", known && waiting && !isListed("Debug hello") && !isListed("Debug digest"),
                    screening.waiting.map { "\($0.id) \($0.messages.count)" }.joined(separator: ", "))
        Debug.check("screener: they are not counted and not announced", count == unread + 1 && center.posted.count == posted + 1 && isPosted("Debug known"),
                    "unread \(unread) → \(count), posted \(center.posted.count - posted)")
        let stays = await isOnServer("Debug hello", .inbox)
        Debug.check("screener: nothing moves on the server", stays)
        let canLeave = await Debug.wait(seconds: 10) { screening.waiting.contains { $0.id == list.email && $0.unsubscribe != nil } }
        Debug.check("screener: knows how to leave the list", canLeave)

        session.openScreener()
        await Debug.pause()
        press(38, "j")
        let opened = await Debug.wait(seconds: 10) { session.reader.header != nil }
        try? await Task.sleep(for: .seconds(1))
        Debug.snapshotWindows(named: "screener")
        await Debug.snapshotDark(named: "screener-dark")
        Debug.check("screener: looking at a sender does not mark as read",
                    session.isShowingScreener && opened && screening.waiting.allSatisfy { $0.unreadCount == $0.messages.count })

        if let sender = screening.waiting.first(where: { $0.id == list.email }) {
            session.unsubscribeAndBlock(sender)
            let left = await Debug.wait(seconds: 10) { screening.waiting.count == 2 && screening.policy.rules.contains { $0.key.rawValue == list.email && $0.decision == .blocked } }
            let isUnsubscribed = (try? await session.store.unsubscribe(of: sender.latest.id).fetch())??.unsubscribed != nil
            Debug.check("screener: unsubscribe and block", left && isUnsubscribed, "left=\(left) unsubscribed=\(isUnsubscribed) \(session.notice ?? "")")
        }
        session.allowSenders([SenderKey(address: stranger.email)!])
        session.block([SenderKey(address: other.email)!], cleaning: true)
        let empty = await Debug.wait(seconds: 5) { screening.waiting.isEmpty }
        await Debug.pause()
        Debug.snapshotWindows(named: "screener-empty")
        await open(.inbox)
        let trashed = await Debug.waitFor(seconds: 10) { await isOnServer("Debug pitch", .trash) }
        Debug.check("screener: allowed mail is in Inbox, blocked in Trash",
                    empty && !session.isShowingScreener && isListed("Debug hello") && isListed("Debug hello again") && !isListed("Debug pitch") && trashed)

        await deliver("Debug second pitch", from: EmailAddress(name: "Lee Late", email: "lee@late.example"))
        let held = await Debug.wait(seconds: 10) { screening.waiting.count == 1 }
        session.openScreener()
        session.setScreening(false)
        let shown = await arrived("Debug second pitch")
        Debug.check("screener: turning it off shows everything", held && shown && !session.isShowingScreener)
    }

    func notifications() async {
        await open(.inbox)
        let quiet = EmailAddress(email: "quiet@noise.example"), loud = EmailAddress(email: "loud@noise.example")
        session.setNotification(.never, for: [SenderKey(rawValue: "@noise.example")!])
        session.setNotification(.always, for: [SenderKey(address: loud.email)!])
        _ = await Debug.wait(seconds: 5) { screening.policy.rules.count { $0.notification != nil } == 2 }
        await deliver("Debug quiet", from: quiet)
        _ = await arrived("Debug quiet")
        model.preferences.value.importantNotificationsOnly = true
        await deliver("Debug ordinary", from: writer)
        await deliver("Debug loud", from: loud)
        let isLoud = await Debug.wait(seconds: 10) { isPosted("Debug loud") }
        Debug.check("notifications: a sender is stronger than the settings", isLoud && !isPosted("Debug quiet") && !isPosted("Debug ordinary"))
        model.preferences.value.importantNotificationsOnly = false
    }

    func settings() async {
        // The pages as they are, higher than the window: all of a page is in one picture.
        for (pane, name) in [(SettingsPane.smartInbox, "smart"), (.general, "general"), (.shortcuts, "shortcuts")] {
            model.settingsPane = pane
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 1250), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(model: model))
            window.orderBack(nil)
            await Debug.pause()
            Debug.snapshotWindows(named: "settings-\(name)")
            window.close()
        }
        if let filters = fake.filters {
            await filters.setFailure(FilterError.accessNotGranted)
            session.block([SenderKey(address: "another@spam.example")!])
            Debug.check("settings: says that access is missing", await Debug.wait(seconds: 5) { screening.filterProblem == .accessNeeded })
        }
    }
}
#endif
