#if DEBUG
import AppKit
import PDFKit
import SwiftUI
import ZestCore
import ZestEngine
import ZestMime
import ZestSearch
import ZestStore

// `-debug-reading`: leaving mailing lists, printing and sources, `mailto:` links, the operators of the search. Meant for the
// demo, `-fake` or `-fake-folders`. Nothing leaves the Mac: the senders' servers and the browser are played here.
extension DebugSupport {
    static func readingScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil }), let session = model.session, let fake = model.environment.fakeConnector?.backend else {
            check("reading: demo", false)
            return log("DONE")
        }
        model.section = .mail
        NSApp.appearance = NSAppearance(named: .aqua)
        let loaded = await wait(seconds: 20) { session.messageList.rows.count > 5 && session.status.lastSyncedAt != nil }
        check("reading: the demo is loaded", loaded)
        await readingUnsubscribe(model: model, session: session, fake: fake)
        await readingDocuments(session: session, fake: fake)
        await readingMailto(model: model, session: session)
        await readingSearch(session: session, fake: fake)
        ExternalLinks.intercept = nil
        NSApp.appearance = nil
        log("DONE")
    }

    private static func open(_ subject: String, in session: MailSession) async -> MessageID? {
        _ = await wait(seconds: 10) { session.messageList.rows.contains { $0.subject.contains(subject) } }
        guard let row = session.messageList.rows.first(where: { $0.subject.contains(subject) }) else { return nil }
        session.selectedMessageID = row.id
        _ = await wait(seconds: 10) { session.reader.header?.id == row.id && session.reader.content != nil }
        return row.id
    }

    private static func moment() async { try? await Task.sleep(for: .milliseconds(600)) }

    // MARK: - Mailing lists

    private static func readingUnsubscribe(model: AppModel, session: MailSession, fake: FakeBackend) async {
        guard let demo = model.environment.demoUnsubscribe else { return check("unsubscribe: demo", false) }
        let list = session.reader.unsubscribe
        var pages: [URL] = []
        ExternalLinks.intercept = { pages.append($0) }

        // One click: the signature is good, so no questions.
        guard await open("5 tips", in: session) != nil else { return check("unsubscribe: the newsletter", false) }
        let offered = await wait(seconds: 3) { list.found != nil }
        check("unsubscribe: offered, nothing sent", offered && !list.isUnsubscribed && demo.requests.isEmpty, "\(String(describing: list.method))")
        await moment()
        snapshotWindows(named: "unsubscribe-offer")
        demo.fail(with: OneClickRequest.Failure.refused(status: 503))
        list.start()
        let failed = await wait(seconds: 5) { if case .failed = list.step { true } else { false } }
        check("unsubscribe: a failure is told and not remembered", failed && !list.isUnsubscribed, "\(list.step)")
        await moment()
        snapshotWindows(named: "unsubscribe-failed")
        demo.fail(with: nil)
        list.send()
        let left = await wait(seconds: 5) { list.isUnsubscribed && list.step == .start }
        check("unsubscribe: one click", left && demo.requests.count == 2 && list.hasJustLeft, "requests=\(demo.requests.count)")
        await moment()
        snapshotWindows(named: "unsubscribe-done")
        await snapshotDark(named: "unsubscribe-done-dark")

        // By a message: the address is shown first.
        let sentBefore = await fake.acceptedMessages().count
        if await open("getaway", in: session) != nil {
            _ = await wait(seconds: 3) { list.found != nil }
            list.start()
            check("unsubscribe: a message asks first", list.step == .asking && list.destination.contains("@"), list.destination)
            await moment()
            snapshotWindows(named: "unsubscribe-mail")
            list.send()
            let isDone = await wait(seconds: 5) { list.isUnsubscribed }
            let isSent = await waitFor(seconds: 15) { await fake.acceptedMessages().count == sentBefore + 1 }
            check("unsubscribe: the message goes out", isDone && isSent, "done=\(isDone) sent=\(isSent)")
        } else { check("unsubscribe: by a message", false) }

        // Without a signature the request asks too; a page is only opened.
        func deliver(_ subject: String, _ lines: [String]) async {
            _ = try? await fake.deliver(from: EmailAddress(name: "Debug List", email: "list@debug.example"), subject: subject, headerLines: lines)
        }
        await deliver("Debug unsigned list", FakeMessage.listHeader(id: "a.debug.example", links: ["https://lists.debug.example/u"], oneClick: true, dkim: nil))
        if await open("Debug unsigned list", in: session) != nil {
            _ = await wait(seconds: 3) { list.found != nil }
            let before = demo.requests.count
            list.start()
            await moment()
            snapshotWindows(named: "unsubscribe-unverified")
            check("unsubscribe: an unverified request asks and names the host", list.step == .asking && list.destination == "lists.debug.example" && demo.requests.count == before)
            list.dismiss()
        } else { check("unsubscribe: unverified", false) }
        await deliver("Debug page list", FakeMessage.listHeader(id: "b.debug.example", links: ["https://lists.debug.example/page"]))
        if await open("Debug page list", in: session) != nil {
            _ = await wait(seconds: 3) { list.found != nil }
            list.start()
            await moment()
            snapshotWindows(named: "unsubscribe-page")
            check("unsubscribe: the page opens in the browser", pages.map(\.absoluteString) == ["https://lists.debug.example/page"] && list.step == .onPage && !list.isUnsubscribed)
            list.confirmPage()
            check("unsubscribe: the user says it is done", await wait(seconds: 3) { list.isUnsubscribed })
        } else { check("unsubscribe: by a page", false) }
        let known = (try? await session.store.subscriptions(of: session.accountID).fetch()) ?? []
        check("unsubscribe: the list of subscriptions", known.count >= 4 && known.count { $0.unsubscribed != nil } == 3,
              known.map { "\($0.id):\($0.messageCount)" }.joined(separator: " "))
        session.selectedMessageID = nil
    }

    // MARK: - Paper and files

    private static func readingDocuments(session: MailSession, fake: FakeBackend) async {
        guard let window = mainWindow else { return check("documents: window", false) }
        func save(_ document: PDFDocument, _ name: String) {
            try? document.dataRepresentation()?.write(to: outputFolder.appendingPathComponent("\(name).pdf"))
            guard let page = document.page(at: 0) else { return }
            let image = page.thumbnail(of: NSSize(width: 800, height: 1100), for: .mediaBox)
            guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: outputFolder.appendingPathComponent("pdf-\(name).png"))
        }
        if let id = await open("5 tips", in: session) {
            do {
                let document = try await session.pdf(of: id, wholeConversation: false, in: window)
                save(document, "message")
                let text = document.string ?? ""
                check("documents: a message as PDF", document.pageCount > 0 && text.contains("From:") && text.contains("5 tips"), "pages=\(document.pageCount) letters=\(text.count)")
            } catch { check("documents: a message as PDF", false, ErrorText.describe(error)) }
            do {
                let original = try await session.original(of: id)
                let all = try await MessageSource.read(original, headersOnly: false), headers = try await MessageSource.read(original, headersOnly: true)
                check("documents: the source and the headers", all.text.hasPrefix(headers.text.prefix(40)) && headers.text.contains("List-Unsubscribe") && all.text.count > headers.text.count,
                      "source=\(all.text.count) headers=\(headers.text.count)")
            } catch { check("documents: the source", false, ErrorText.describe(error)) }
            session.showSource(headersOnly: true)
            let isShown = await wait(seconds: 5) { !SourceWindows.shared.windows.isEmpty }
            await moment()
            if let source = SourceWindows.shared.windows.first, let press = key(3, "f", .command, in: source) {
                let isHandled = source.performKeyEquivalent(with: press)
                await moment()
                snapshotWindows(named: "headers")
                let isFinding = source.contentView.map { !views(NSSearchField.self, in: $0).isEmpty } ?? false
                check("documents: the window with headers, ⌘F", isShown && isHandled && isFinding, source.title)
                source.close()
            } else { check("documents: the window with headers", false) }
            check("documents: the window is gone", SourceWindows.shared.windows.isEmpty)
            check("documents: the name of a file", !session.fileName(id).contains("/") && !session.fileName(id).contains(":"), session.fileName(id))
        } else { check("documents: a message", false) }

        // A conversation: every message with its own header.
        let friend = EmailAddress(name: "Debug Friend", email: "friend@debug.example")
        var parent: RemoteMessageID?
        for index in 0..<3 {
            parent = try? await fake.deliver(from: friend, subject: (index == 0 ? "" : "Re: ") + "Debug thread", text: "Answer number \(index + 1).",
                                             date: Date().addingTimeInterval(Double(index - 3) * 60), replyingTo: parent)
        }
        _ = await wait(seconds: 15) { (session.messageList.rows.first { $0.subject.contains("Debug thread") }).flatMap { session.messageList.conversation(of: $0.id) }?.messages.count == 3 }
        if let conversation = await open("Debug thread", in: session) {
            _ = await wait(seconds: 10) { session.conversation.isConversation }
            do {
                let document = try await session.pdf(of: conversation, wholeConversation: true, in: window)
                save(document, "conversation")
                let count = (document.string ?? "").components(separatedBy: "From:").count - 1
                let expected = session.conversation.messages.filter { !$0.row.isDraft }.count
                check("documents: a conversation as PDF", count >= expected && expected > 1, "headers=\(count) messages=\(expected)")
            } catch { check("documents: a conversation as PDF", false, ErrorText.describe(error)) }
        } else { check("documents: a conversation", false) }
        let titles = NSApp.mainMenu?.items.first { $0.title == "File" }?.submenu?.items.map(\.title) ?? []
        check("documents: the File menu", ["Print…", "Export as PDF…", "Save Original…", "Show All Headers", "View Source"].allSatisfy(titles.contains) && titles.contains { $0.hasPrefix("Close") },
              titles.joined(separator: " | "))
        session.selectedMessageID = nil
    }

    // MARK: - Links to addresses

    private static func readingMailto(model: AppModel, session: MailSession) async {
        guard let url = URL(string: "mailto:ann@example.com,bob@example.com?cc=carol@example.com&subject=Spring%20plans&body=Hello%0D%0A%0D%0ASee%20you") else { return }
        // The default address of the demo may have a signature from the server already: `isDefault` would leave that one in place.
        let identity = (try? await session.store.senders(of: session.accountID).fetch())?.defaultIdentity
        let signature = try? await session.store.addSignature(name: "Debug", html: "<p>Best,</p><p>Debug</p>", account: session.accountID)
        if let identity, let signature { try? await session.store.setSignature(.chosen(signature), of: identity.id) }
        // The way macOS hands a link over.
        NSApp.delegate?.application?(NSApp, open: [url])
        let isOpen = await wait(seconds: 5) { !session.composers.debugControllers.isEmpty }
        guard isOpen, let controller = session.composers.debugControllers.first else { return check("mailto: a window opens", false) }
        await moment()
        snapshotWindows(named: "mailto")
        let content = (try? await session.store.draft(controller.model.id).fetch())?.content
        let html = content?.html ?? ""
        let text = html.range(of: "See you"), signed = html.range(of: "Best,")
        check("mailto: filled in", content?.to.map(\.email) == ["ann@example.com", "bob@example.com"] && content?.cc.map(\.email) == ["carol@example.com"]
              && content?.subject == "Spring plans" && text != nil, html)
        check("mailto: the signature of the default address is under the text", signature != nil && content?.signatureID == signature
              && text.flatMap { text in signed.map { text.upperBound <= $0.lowerBound } } == true, html)
        await controller.model.discard()
        _ = await wait(seconds: 3) { session.composers.isEmpty }

        // Without a text it starts like any other message.
        if let bare = URL(string: "mailto:ann@example.com") { NSApp.delegate?.application?(NSApp, open: [bare]) }
        _ = await wait(seconds: 5) { !session.composers.debugControllers.isEmpty }
        if let controller = session.composers.debugControllers.first {
            await moment()
            let link = (try? await session.store.draft(controller.model.id).fetch())?.content
            let plain = try? await session.engine.createDraft(signed: true)
            let usual = if let plain { (try? await session.store.draft(plain).fetch())?.content } else { DraftContent?.none }
            check("mailto: without a text, signed as a new message", link?.to.map(\.email) == ["ann@example.com"] && link?.signatureID == signature
                  && usual != nil && link?.html == usual?.html, link?.html ?? "-")
            if let plain { try? await session.engine.discardDraft(plain) }
            await controller.model.discard()
            _ = await wait(seconds: 3) { session.composers.isEmpty }
        } else { check("mailto: without a text", false) }
        if let identity { try? await session.store.setSignature(identity.signature, of: identity.id) }
        if let signature { try? await session.store.removeSignature(signature) }

        model.settingsPane = .general
        let handler = model.mailHandler
        check("mailto: not the default app in the demo", !handler.isThisApp && handler.appName != nil)
        func picture(_ name: String) {
            let host = NSHostingView(rootView: GeneralSettingsView(preferences: model.preferences, loginItem: model.loginItem, mailHandler: handler,
                                                                     access: model.notificationAccess)
                .frame(width: 700, height: 860).background(Theme.Palette.canvas))
            host.frame = NSRect(x: 0, y: 0, width: 700, height: 860)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: outputFolder.appendingPathComponent("settings-\(name).png"))
        }
        picture("before")
        await handler.makeDefault()
        picture("after")
        check("mailto: made default", handler.isThisApp && handler.error == nil)
    }

    // MARK: - Search

    private static func readingSearch(session: MailSession, fake: FakeBackend) async {
        let search = session.search
        guard let window = mainWindow else { return check("search: window", false) }
        window.makeKeyAndOrderFront(nil)
        /// Types the query and waits until the results fit.
        func find(_ text: String, _ fits: @escaping (MessageRow) -> Bool) async -> Bool {
            search.query = text
            let isDone = await wait(seconds: 8) { !search.isSearching && !search.results.isEmpty && search.results.allSatisfy { fits($0.row) } }
            // The server's finds must fit too.
            _ = await wait(seconds: 8) { search.serverState != .searching }
            return isDone && !search.results.isEmpty && search.results.allSatisfy { fits($0.row) }
        }
        let sender = session.messageList.rows.compactMap { $0.from.first }.first { $0.name?.contains(" ") == true && !session.isOwn($0) }
        guard let sender, let name = sender.name?.split(separator: " ").first.map(String.init) else { return check("search: a sender", false) }
        check("search: is:unread", await find("is:unread ") { !$0.isRead }, "\(search.results.count)")
        await moment()
        snapshotWindows(named: "search-unread")
        check("search: -is:unread", await find("-is:unread ") { $0.isRead }, "\(search.results.count)")
        check("search: has:attachment", await find("has:attachment ") { $0.hasAttachments }, "\(search.results.count)")
        check("search: from:", await find("from:\(name) ") { row in row.from.contains { ($0.name ?? $0.email).localizedCaseInsensitiveContains(name) } }, "\(name) \(search.results.count)")
        let week = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-8 * 86_400)
        check("search: newer_than:7d", await find("newer_than:7d ") { $0.date > week }, "\(search.results.count)")
        check("search: before:7d", await find("before:7d ") { $0.date < week.addingTimeInterval(2 * 86_400) }, "\(search.results.count)")
        check("search: in:sent", await find("in:sent ") { $0.from.contains { session.isOwn($0) } }, "\(search.results.count)")
        check("search: to:me", await find("to:me is:unread ") { !$0.isRead && $0.to.contains { session.isOwn($0) } }, "\(search.results.count)")

        // Several filters and one that means nothing.
        search.query = "from:\(name) in:nowhere before:soon has:attachment newer_than:1y "
        _ = await wait(seconds: 3) { !search.isSearching }
        check("search: an unknown folder finds nothing and says why", search.results.isEmpty && search.filters.count == 5 && search.filters.count { $0.problem != nil } == 2,
              search.filters.map(\.title).joined(separator: " | "))
        await moment()
        snapshotWindows(named: "search-chips")
        await snapshotDark(named: "search-chips-dark")
        if let nowhere = search.filters.first(where: { $0.title.contains("nowhere") }) { search.remove(nowhere) }
        check("search: a filter is removed from the text", search.query == "from:\(name) before:soon has:attachment newer_than:1y", search.query)

        // Completions.
        search.query = "is:"
        check("search: values are offered", search.completions.map(\.insertion).contains("is:unread") && search.isIncomplete, search.completions.map(\.insertion).joined(separator: " "))
        await moment()
        snapshotWindows(named: "search-completions")
        _ = search.moveSuggestion(1)
        let isChosen = search.chooseHighlighted()
        check("search: a value is chosen with the keys", isChosen && search.query == "is:unread ", search.query)
        search.query = "in:"
        check("search: folders are offered", search.completions.contains { $0.insertion == "in:inbox" }, search.completions.map(\.insertion).joined(separator: " "))
        search.query = "su"
        check("search: names are offered, Tab finishes", search.complete() && search.query == "subject:", search.query)

        // Recent searches.
        search.clearRecents()
        for index in 1...11 {
            search.query = "query \(index)"
            search.remember()
        }
        search.query = "is:unread"
        search.remember()
        search.clear()
        check("search: ten recent searches", search.recents.count == 10 && search.recents.first == "is:unread" && session.settings.strings(.recentSearches) == search.recents,
              search.recents.joined(separator: " | "))
        if let field = window.contentView.flatMap({ views(NSTextField.self, in: $0).first { $0.isEditable } }) { window.makeFirstResponder(field) }
        let isShown = await wait(seconds: 3) { search.isShowingRecents }
        await moment()
        snapshotWindows(named: "search-recent")
        check("search: shown in the empty field", isShown)
        if isShown {
            _ = search.moveSuggestion(1)
            check("search: a recent one is chosen with the keys", search.chooseHighlighted() && search.query == "is:unread" && !search.isShowingSuggestions, search.query)
        }
        search.clear()
        search.removeRecent("is:unread")
        check("search: a recent one is removed", search.recents.count == 9 && !search.recents.contains("is:unread"))
        search.clearRecents()
    }
}
#endif
