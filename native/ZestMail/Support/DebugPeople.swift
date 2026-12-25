#if DEBUG
import AppKit
import ZestCore
import ZestEngine
import ZestStore

// `-debug-people`: the subscriptions window and the person view, in the real windows. For the demo: with `-fake` and
// `-fake-folders` one mailbox, with `-fake-accounts` two.
extension DebugSupport {
    static func peopleScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil && model.contacts != nil }), let session = model.session,
              let fake = model.environment.fakeConnector?.mailboxes.first?.backend else { return check("people: demo", false) }
        model.section = .mail
        NSApp.appearance = NSAppearance(named: .aqua)
        let loaded = await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil }
        check("people: the demo is loaded", loaded)
        await subscriptionsWindow(model: model, session: session, fake: fake)
        await personPanel(model: model, session: session)
        await personWindow(model: model, session: session)
        if model.sessions.count > 1 { await withoutHubspot(model: model, session: model.sessions[1]) }
        NSApp.appearance = nil
        log("DONE")
    }

    private static func window(_ title: String) -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.title == title } }

    /// On the server.
    private static func inTrash(_ prefix: String, _ fake: FakeBackend) async -> Int {
        guard let trash = await fake.mailboxID(for: .trash) else { return -1 }
        return await fake.headers(in: trash).count { $0.subject.hasPrefix(prefix) }
    }

    // MARK: - Subscriptions

    private static func subscriptionsWindow(model: AppModel, session: MailSession, fake: FakeBackend) async {
        let lists = session.subscriptions
        var opened: [URL] = []
        lists.openPage = { opened.append($0) }
        func deliver(_ count: Int, _ name: String, _ host: String, _ lines: [String]) async {
            for index in 1...count {
                _ = try? await fake.deliver(from: EmailAddress(name: name, email: "news@\(host)"), subject: "Debug \(name) \(index)",
                                            date: Date().addingTimeInterval(Double(-index * 5) * 86_400), headerLines: lines)
            }
        }
        let secure = "https://a.debug.example/u?id=1"
        await deliver(8, "Alpha Weekly", "a.debug.example", FakeMessage.listHeader(id: "alpha.a.debug.example", links: [secure], oneClick: true))
        await deliver(3, "Beta Digest", "b.debug.example", FakeMessage.listHeader(id: "beta.b.debug.example", links: ["mailto:leave@b.debug.example"]))
        await deliver(2, "Gamma Page", "c.debug.example", ["List-Id: <gamma.c.debug.example>", "List-Unsubscribe: <http://c.debug.example/u>"])
        await deliver(4, "Delta Notices", "d.debug.example", ["Precedence: bulk"])
        session.refresh()
        model.showSubscriptions()
        guard await wait(seconds: 5, { window("Subscriptions") != nil }) else { return check("subscriptions: the window opens", false) }
        let isThere = await wait(seconds: 20) { (lists.lists?.count ?? 0) >= 6 && lists.coverage.isComplete }
        func row(_ name: String) -> MailSubscription? { lists.lists?.first { $0.sender.name == name } }
        check("subscriptions: lists and bulk senders, nothing downloaded", isThere && row("Alpha Weekly")?.messageCount == 8 && row("Delta Notices")?.latestOffering == nil,
              (lists.lists ?? []).map { "\($0.id):\($0.recentCount)/\($0.messageCount)" }.joined(separator: " "))
        check("subscriptions: 30 days", row("Alpha Weekly")?.recentCount == 5 || row("Alpha Weekly")?.recentCount == 6, "\(row("Alpha Weekly")?.recentCount ?? -1)")
        check("subscriptions: everything is checked", lists.coverage.isComplete, "\(lists.coverage.examined) of \(lists.coverage.total)")
        await pause()
        snapshotWindows(named: "subscriptions")
        await snapshotDark(named: "subscriptions-dark")
        lists.sort(by: .total)
        let byTotal = lists.shown.first?.sender.name == "Alpha Weekly"
        lists.filter = "digest"
        check("subscriptions: sorted and filtered", byTotal && lists.shown.map(\.id) == ["beta.b.debug.example"], "\(lists.shown.map(\.id))")
        lists.filter = ""

        // Refused: nothing is deleted.
        guard let alpha = row("Alpha Weekly"), let beta = row("Beta Digest"), let gamma = row("Gamma Page"), let delta = row("Delta Notices") else { return }
        model.environment.demoUnsubscribe?.fail(with: OneClickRequest.Failure.refused(status: 503))
        lists.unsubscribe(from: [alpha], thenDelete: true)
        let failed = await wait(seconds: 10) { if case .failed = lists.steps[alpha.id] { true } else { false } }
        _ = await wait(seconds: 3) { row("Alpha Weekly")?.failure != nil }
        check("subscriptions: a refusal is remembered, nothing is deleted", failed && row("Alpha Weekly")?.failure != nil && row("Alpha Weekly")?.messageCount == 8)
        lists.unsubscribe(from: [beta])
        let asks = await wait(seconds: 10) { lists.steps[beta.id] == .asking(isMail: true, destination: "leave@b.debug.example") }
        check("subscriptions: a message asks first", asks)
        lists.unsubscribe(from: [gamma])
        let onPage = await wait(seconds: 10) { lists.steps[gamma.id] == .onPage("c.debug.example") }
        check("subscriptions: a page opens in the browser", onPage && opened.map(\.host) == ["c.debug.example"], "\(opened)")
        await pause()
        snapshotWindows(named: "subscriptions-steps")
        lists.confirmPage(gamma)
        check("subscriptions: the user says it is done", await wait(seconds: 5) { row("Gamma Page")?.unsubscribed != nil })
        lists.dismiss(beta)
        lists.dismiss(alpha)

        // Several at once: the verified one goes, the message asks in its row.
        model.environment.demoUnsubscribe?.fail(with: nil)
        lists.toggle(alpha); lists.toggle(beta); lists.toggle(delta)
        await pause()
        snapshotWindows(named: "subscriptions-marked")
        lists.unsubscribe(from: lists.chosen, thenDelete: true)
        let gone = await wait(seconds: 10) { row("Alpha Weekly") == nil && lists.steps[beta.id] != .working }
        _ = await waitFor(seconds: 15) { await inTrash("Debug Alpha", fake) == 8 }
        let trashed = await inTrash("Debug Alpha", fake)
        check("subscriptions: unsubscribe and delete all", gone && trashed == 8 && row("Beta Digest")?.messageCount == 3 && row("Delta Notices")?.messageCount == 4, "in Trash \(trashed)")
        _ = await wait(seconds: 3) { session.actionToast != nil }
        await pause()
        snapshotWindows(named: "subscriptions-deleted")
        session.undoLastAction()
        let isBack = await wait(seconds: 10) { row("Alpha Weekly")?.messageCount == 8 }
        check("subscriptions: Undo brings the messages back, not the subscription", isBack && row("Alpha Weekly")?.unsubscribed != nil && row("Alpha Weekly")?.inboxCount == 8,
              "inbox \(row("Alpha Weekly")?.inboxCount ?? -1)")
        lists.confirm(beta)
        check("subscriptions: agreed, then deleted", await wait(seconds: 15) { row("Beta Digest") == nil })

        if let block = lists.blockSender {
            block(delta)
            let isBlocked = await wait(seconds: 5) { lists.isBlocked(delta) }
            await pause()
            snapshotWindows(named: "subscriptions-blocked")
            block(delta)
            check("subscriptions: a sender is blocked and unblocked", await wait(seconds: 5) { isBlocked && !lists.isBlocked(delta) } && row("Delta Notices")?.messageCount == 4)
        } else { check("subscriptions: a sender is blocked and unblocked", false, "no button") }

        // Works without a network.
        await fake.setPersistentFailure(.offline)
        lists.archiveAll([delta])
        check("subscriptions: Archive All offline", await wait(seconds: 5) { row("Delta Notices")?.inboxCount == 0 && row("Delta Notices")?.messageCount == 4 })
        await fake.setPersistentFailure(nil)
        session.refresh()
        check("subscriptions: it reaches the server", await wait(seconds: 20) { session.pendingActionCount == 0 })

        // Mail that came before the headers were asked for, and the server does not answer: how far the check has got.
        await fake.setHeadersHaveLists(false)
        await fake.setPersistentFailure(.offline, for: [.fetchListHeaders])
        await deliver(5, "Epsilon Old", "e.debug.example", ["List-Id: <old.e.debug.example>"])
        session.refresh()
        let isPartial = await wait(seconds: 20) { lists.coverage.total - lists.coverage.examined == 5 }
        await pause()
        snapshotWindows(named: "subscriptions-partial")
        await fake.setPersistentFailure(nil)
        session.refresh()
        let isFound = await wait(seconds: 20) { row("Epsilon Old")?.messageCount == 5 && lists.coverage.isComplete }
        check("subscriptions: old mail is looked through in the background", isPartial && isFound, "\(lists.coverage.examined) of \(lists.coverage.total)")
        await fake.setHeadersHaveLists(true)

        model.search("from:" + alpha.sender.email, in: session)
        check("subscriptions: Show Messages", await wait(seconds: 5) { session.search.results.flatMap { [$0.row] + $0.others }.filter { $0.subject.hasPrefix("Debug Alpha") }.count == 8 },
              "\(session.search.results.count)")
        session.search.clear()
        window("Subscriptions")?.close()
        lists.markAll(false)
    }

    // MARK: - The person

    private static func personPanel(model: AppModel, session: MailSession) async {
        guard let maya = session.messageList.rows.first(where: { $0.from.first?.name == "Maya Chen" }), let sender = maya.from.first else {
            return check("person: Maya is in the demo", false)
        }
        session.selectedMessageID = maya.id
        _ = await wait(seconds: 10) { session.reader.header?.id == maya.id }
        let hubspot = session.hubspot
        let hadHubspot = hubspot?.isPanelShown == true
        await pause()
        snapshotWindows(named: "person-hubspot-tab")
        session.person.open(sender)
        let panel = session.person, person = session.person.person
        let isShown = await wait(seconds: 5) { panel.isShown && person.conversations?.isEmpty == false && person.summary != nil && person.meetings != nil }
        check("person: a click on the sender", isShown && hubspot?.isPanelShown != true, "hubspot was \(hadHubspot)")
        check("person: conversations and numbers", (person.summary?.received ?? 0) > 0, "\(person.summary.debugDescription)")
        check("person: meetings", person.meetings?.isEmpty == false || model.calendar == nil, "\(person.meetings?.upcoming.count ?? -1) upcoming, \(person.meetings?.past.count ?? -1) past")
        await pause()
        snapshotWindows(named: "person-panel")
        await snapshotDark(named: "person-panel-dark")
        if hadHubspot {
            hubspot?.toggle()
            let isHubspot = await wait(seconds: 3) { hubspot?.isPanelShown == true && !panel.isShown }
            panel.toggle()
            check("person: ⇧H and ⇧P switch the panel", isHubspot && panel.isShown && hubspot?.isPanelShown == false)
        }
        panel.close()
        check("person: the whole panel closes", !panel.isShown && hubspot?.isPanelShown != true)
        if hadHubspot { hubspot?.toggle() }

        // Files, once the message is downloaded.
        if let row = session.messageList.rows.first(where: \.hasAttachments), let from = row.from.first, !session.isOwn(from) {
            session.selectedMessageID = row.id
            session.person.open(from)
            check("person: files", await wait(seconds: 10) { person.files?.files.isEmpty == false }, "\(person.files?.files.map(\.attachment.filename) ?? [])")
            await pause()
            snapshotWindows(named: "person-files")
        }
        panel.setOpen(false)
    }

    private static func withoutHubspot(model: AppModel, session: MailSession) async {
        model.show(session)
        model.showMainWindow()
        _ = await wait(seconds: 10) { !session.messageList.rows.isEmpty }
        session.selectedMessageID = session.messageList.rows.first { !session.isOwn($0.from.first) }?.id
        session.person.toggle()
        // Right after a search, with the list still scrolling: the window has to follow the mailbox all the same.
        let isShown = await wait(seconds: 5) { session.person.isShown && session.person.person.summary != nil }
        let panel = session.person
        check("person: without HubSpot", isShown && session.hubspot?.isOffered != true,
              "shown=\(panel.isShown) missing=\(panel.missingWidth) people=\(panel.people.count) numbers=\(panel.person.summary != nil) hubspot=\(session.hubspot?.isOffered ?? false)")
        await pause()
        snapshotWindows(named: "person-no-hubspot")
        session.person.close()
        check("person: closes", !session.person.isShown && session.hubspot?.isPanelShown != true)
    }

    private static func personWindow(model: AppModel, session: MailSession) async {
        guard let contacts = model.contacts else { return }
        // Not a contact in any of the modes.
        let stranger = EmailAddress(name: "Alpha Weekly", email: "news@a.debug.example")
        model.showPerson(stranger)
        let isShown = await wait(seconds: 5) { window("Contacts") != nil && contacts.person.summary?.received == 8 }
        check("person: somebody who is not a contact", isShown && contacts.person.contact == nil && contacts.visitor == stranger, "\(contacts.person.summary?.received ?? -1)")
        contacts.person.saveNote("Too many letters", of: contacts.person.emails, contact: nil)
        check("person: a note without a contact", await wait(seconds: 3) { contacts.person.note == "Too many letters" })
        await pause()
        snapshotWindows(named: "person-window")
        await snapshotDark(named: "person-window-dark")
        model.addToContacts(contacts.person)
        let isAdded = await wait(seconds: 5) { contacts.selected?.emails == [stranger.email] && contacts.person.contact?.isSaved == true }
        check("person: added, the note comes along", isAdded && contacts.person.contact?.note == "Too many letters", contacts.person.contact?.note ?? "-")
        await pause()
        snapshotWindows(named: "person-contact")
        if let contact = contacts.person.contact { contacts.remove(contact.primary) }
        _ = await wait(seconds: 3) { contacts.person(with: stranger.email) == nil }
        model.searchMail(with: [stranger.email])
        check("person: Search Mail", await wait(seconds: 5) { !session.search.results.isEmpty }, session.search.query)
        session.search.clear()
        window("Contacts")?.close()
    }
}
#endif
