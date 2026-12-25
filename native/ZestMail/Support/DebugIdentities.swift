#if DEBUG
import AppKit
import WebKit
import ZestCore
import ZestEngine
import ZestMime
import ZestStore

// `-debug-identities`: the addresses to write from, signatures, the questions before sending, sending with archiving and the
// contacts, in the real windows. For the demo: with `-fake` the server has addresses and contacts, with `-fake-folders`
// everything is made by hand, with `-fake-accounts` there are two mailboxes.
extension DebugSupport {
    static func identitiesScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        guard await wait(seconds: 10, { model.session != nil && model.contacts != nil }), let session = model.session, let contacts = model.contacts,
              let mailbox = model.environment.fakeConnector?.mailboxes.first else { return check("identities: demo", false) }
        model.section = .mail
        NSApp.appearance = NSAppearance(named: .aqua)
        let loaded = await wait(seconds: 20) { !session.messageList.rows.isEmpty && session.status.lastSyncedAt != nil }
        check("identities: the demo is loaded", loaded)
        if mailbox.identities != nil {
            let isThere = await wait(seconds: 10) { session.senders.settings.identities.count == 2 && !session.senders.settings.signatures.isEmpty }
            check("identities: the server's addresses and signatures", isThere && contacts.serverSenders[session.accountID] == true)
        } else {
            await identitiesByHand(session: session, contacts: contacts)
        }
        await signaturesInMessage(session: session)
        await sendingFromAddress(session: session, fake: mailbox.backend)
        await forgottenAttachment(session: session)
        await sendingAndArchiving(model: model, session: session, fake: mailbox.backend)
        await contactsWindow(model: model, contacts: contacts, mailbox: mailbox)
        await composingSettings(model: model, session: session, mailbox: mailbox)
        NSApp.appearance = nil
        log("DONE")
    }

    // MARK: - Helpers

    private static func composer(_ session: MailSession) async -> ComposeWindowController? {
        _ = await wait(seconds: 10) { session.composers.debugControllers.first?.model.editor.isReady == true }
        return session.composers.debugControllers.first
    }

    private static func text(_ editor: EditorController?, _ script: String = "document.querySelector('.tiptap').innerText") async -> String {
        guard let editor else { return "" }
        return (try? await editor.webView.callAsyncJavaScript("return \(script)", contentWorld: .defaultClient)) as? String ?? ""
    }

    private static func waitText(_ editor: EditorController?, _ condition: (String) -> Bool) async -> String {
        let deadline = ContinuousClock.now + .seconds(5)
        var found = await text(editor)
        while !condition(found), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            found = await text(editor)
        }
        return found
    }

    /// WebKit draws the text itself: a window snapshot may have it empty.
    private static func snapshotEditor(_ editor: EditorController?, named name: String) async { await snapshotEditor(editor?.webView, named: name) }

    /// WebKit draws in a process of its own, and a snapshot of the window may catch the editor empty. This one has what it shows.
    private static func snapshotEditor(_ web: WKWebView?, named name: String) async {
        guard let image = try? await web?.takeSnapshot(configuration: nil), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return log("web \(name): failed") }
        try? png.write(to: outputFolder.appendingPathComponent("web-\(name).png"))
    }

    private static func discard(_ controller: ComposeWindowController?, in session: MailSession) async {
        await controller?.model.discard()
        _ = await wait(seconds: 5) { session.composers.isEmpty }
    }

    private static func press(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags, in window: NSWindow) {
        if let event = key(code, characters, modifiers, in: window) { _ = window.performKeyEquivalent(with: event) }
    }

    private static func answer(_ window: NSWindow, _ response: NSApplication.ModalResponse) async {
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: response) }
        _ = await wait(seconds: 3) { window.attachedSheet == nil }
    }

    private static func question(in window: NSWindow) -> String {
        views(NSTextField.self, in: window.attachedSheet?.contentView).map(\.stringValue).joined(separator: " ")
    }

    // MARK: - Addresses and signatures

    private static func identitiesByHand(session: MailSession, contacts: ContactsModel) async {
        let senders = session.senders, domain = session.email.split(separator: "@").last ?? ""
        check("identities: only the account's address at first", senders.settings.identities.map(\.email) == [session.email]
              && contacts.serverSenders[session.accountID] == false, "\(senders.settings.identities.map(\.email))")
        senders.addIdentity(name: "Northwind Support", email: "support@\(domain)")
        let isAdded = await wait(seconds: 3) { senders.settings.identities.count == 2 }
        var ids: [SignatureID] = []
        for html in ["<p>Alex Morgan</p><p><strong>Northwind</strong></p>", "<p>Northwind Support</p>"] {
            guard let id = await senders.addSignature() else { continue }
            senders.update(id, name: html.contains("Support") ? "Support" : "Main", html: html)
            ids.append(id)
        }
        if ids.count == 2, let support = senders.settings.identities.last { senders.setSignature(.chosen(ids[1]), of: support) }
        await senders.finishWriting()
        _ = await wait(seconds: 3) { senders.settings.signatures.count == 2 && senders.settings.identities.last?.signature != .automatic }
        check("identities: an address and signatures added by hand", isAdded && senders.settings.signatures.map(\.name) == ["Main", "Support"]
              && senders.settings.signature(of: senders.settings.defaultIdentity)?.id == ids.first)
    }

    private static func signaturesInMessage(session: MailSession) async {
        let settings = session.senders.settings
        guard let first = settings.defaultIdentity, let second = settings.identities.first(where: { $0.id != first.id }),
              let own = settings.signature(of: first), let other = settings.signature(of: second) else { return check("signatures: demo", false) }
        func line(_ signature: MailSignature) -> String {
            PlainText.from(html: signature.html).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "?"
        }
        session.compose()
        let window = await composer(session), editor = window?.model.editor
        let start = await waitText(editor) { $0.contains(line(own)) }
        check("signatures: a new message starts with the default address's", start.contains(line(own)) && window?.model.signature == own.id
              && window?.model.sender == first.email && window?.model.hasContent == false, start.debugDescription)
        await pause()
        snapshotWindows(named: "identities-compose")
        await snapshotEditor(editor, named: "identities-compose")

        await editor?.insert("Debug text")
        window?.model.write(from: second)
        let swapped = await waitText(editor) { $0.contains(line(other)) }
        let blocks = await text(editor, "String(document.querySelectorAll('.zest-signature').length)")
        check("signatures: another address brings its own, in the same place", swapped.contains(line(other)) && swapped.contains("Debug text") && blocks == "1"
              && (line(other).contains(line(own)) || !swapped.contains(line(own))), swapped.debugDescription)
        await pause()
        snapshotWindows(named: "identities-compose-second")
        await snapshotEditor(editor, named: "identities-compose-second")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        await pause()
        snapshotWindows(named: "identities-compose-dark")
        await snapshotEditor(editor, named: "identities-compose-dark")
        NSApp.appearance = NSAppearance(named: .aqua)

        window?.model.sign(with: nil)
        let bare = await waitText(editor) { !$0.contains(line(other)) }
        window?.model.write(from: first)
        try? await Task.sleep(for: .milliseconds(400))
        let stays = await text(editor)
        check("signatures: none means none, also after changing the address", bare.contains("Debug text") && !bare.contains(line(other)) && !stays.contains(line(own)))
        window?.model.sign(with: own)
        let back = await waitText(editor) { $0.contains(line(own)) }
        check("signatures: one can be put back", back.contains(line(own)) && back.contains("Debug text"))

        // It survives closing the message and opening it again.
        window?.model.subject = "Debug signature"
        window?.window.performClose(nil)
        _ = await wait(seconds: 5) { session.composers.isEmpty }
        let isKept = await wait(seconds: 10) { session.localDrafts.isEmpty }
        if let drafts = session.sidebar.roleNodes.first(where: { $0.role == .drafts })?.id { session.selectedMailboxID = drafts }
        _ = await wait(seconds: 10) { session.messageList.rows.contains { $0.subject == "Debug signature" } }
        if let row = session.messageList.rows.first(where: { $0.subject == "Debug signature" }) { session.editDraft(row.id) }
        let again = await composer(session)
        let kept = await text(again?.model.editor)
        let marked = await text(again?.model.editor, "String(document.querySelectorAll('.zest-signature').length)")
        check("signatures: a draft from the server still has it", isKept && kept.contains(line(own)) && marked == "1", "blocks=\(marked) \(kept.debugDescription)")
        check("signatures: and it is ticked in the menu", again?.model.signature == own.id && again?.model.hasOtherSignature == false)
        await discard(again, in: session)
        session.openInbox()
        _ = await wait(seconds: 10) { session.messageList.rows.count > 5 }
    }

    private static func sendingFromAddress(session: MailSession, fake: FakeBackend) async {
        guard let second = session.senders.settings.identities.last else { return }
        session.compose()
        let window = await composer(session)
        window?.model.to = [EmailAddress(email: "ann@example.com")]
        window?.model.subject = "Debug from"
        window?.model.write(from: second)
        window?.send()
        _ = await wait(seconds: 5) { session.composers.isEmpty }
        _ = try? await session.engine.flushDrafts()
        var from: [EmailAddress] = []
        let isSent = await waitFor(seconds: 20) {
            guard let sent = await fake.mailboxID(for: .sent), let header = await fake.headers(in: sent).first(where: { $0.subject == "Debug from" }) else { return false }
            from = header.from
            return true
        }
        check("identities: the message goes out from the chosen address", isSent && from.first?.email == second.email && from.first?.name == second.name, "\(from)")
    }

    // MARK: - Before sending

    private static func forgottenAttachment(session: MailSession) async {
        session.compose()
        let controller = await composer(session)
        guard let controller else { return check("attachment: compose", false) }
        controller.model.to = [EmailAddress(email: "ann@example.com")]
        await controller.model.editor.insert("Отчёт во вложении")
        press(36, "\r", .command, in: controller.window)
        let asksSubject = await wait(seconds: 3) { question(in: controller.window).contains("without a subject") }
        await answer(controller.window, .alertFirstButtonReturn)
        let asksFile = await wait(seconds: 3) { question(in: controller.window).contains("without an attachment") }
        await pause()
        snapshotWindows(named: "identities-attachment")
        await answer(controller.window, .alertSecondButtonReturn)
        await pause()
        check("attachment: asks about the subject, then about the file; Cancel keeps the message", asksSubject && asksFile && !session.composers.isEmpty
              && !controller.model.isSending, "subject=\(asksSubject) file=\(asksFile)")

        let file = outputFolder.appendingPathComponent("report.txt")
        try? Data("report".utf8).write(to: file)
        controller.model.subject = "Debug attachment"
        controller.model.attach([file])
        controller.send()
        let sends = await wait(seconds: 5) { session.composers.isEmpty }
        check("attachment: with a file there is no question", sends)
        if case let .queued(id) = session.toast { session.undoSend(id) }
        await discard(await composer(session), in: session)
    }

    private static func sendingAndArchiving(model: AppModel, session: MailSession, fake: FakeBackend) async {
        _ = try? await fake.deliver(from: EmailAddress(name: "Debug Asker", email: "asker@debug.example"), subject: "Debug question", text: "Well?")
        let list = session.messageList
        func row() -> MessageRow? { list.rows.first { $0.subject == "Debug question" } }
        guard await wait(seconds: 20, { row() != nil }), let asked = row() else { return check("archive: a message", false) }
        session.selectedMessageID = asked.id
        _ = await wait(seconds: 10) { session.reader.content != nil }
        session.reply(.reply)
        guard let reply = await composer(session) else { return check("archive: a reply", false) }
        await reply.model.editor.insert("Yes")
        await pause()
        snapshotWindows(named: "identities-reply")
        press(36, "\r", [.command, .shift], in: reply.window)
        let isGone = await wait(seconds: 5) { session.composers.isEmpty && row() == nil }
        let isElsewhere = await wait(seconds: 3) { session.selectedMessageID != asked.id }
        check("archive: ⇧⌘⏎ sends a reply and archives", isGone && isElsewhere, "gone=\(isGone) selection moved=\(isElsewhere)")
        await pause()
        snapshotWindows(named: "identities-archived")
        guard case let .queued(id) = session.toast else { return check("archive: undo", false) }
        session.undoSend(id)
        let isBack = await wait(seconds: 5) { row() != nil && !session.composers.isEmpty }
        check("archive: undo brings back the message and the conversation", isBack)
        _ = await composer(session)

        // As the default: ⌘⏎ does it.
        model.preferences.value.sendsAndArchives = true
        await pause()
        snapshotWindows(named: "identities-reply-default")
        session.composers.debugControllers.first?.send()
        let isArchived = await wait(seconds: 5) { session.composers.isEmpty && row() == nil }
        _ = try? await session.engine.flushDrafts()
        let isSent = await waitFor(seconds: 20) {
            guard let sent = await fake.mailboxID(for: .sent), let inbox = await fake.mailboxID(for: .inbox) else { return false }
            let isSent = await fake.headers(in: sent).contains { $0.subject == "Re: Debug question" }
            let isInInbox = await fake.headers(in: inbox).contains { $0.subject == "Debug question" }
            return isSent && !isInInbox
        }
        model.preferences.value.sendsAndArchives = false
        check("archive: as the default action, on the server too", isArchived && isSent, "local=\(isArchived) server=\(isSent)")
        session.selectedMessageID = nil
    }

    // MARK: - Contacts

    private static var contactsNSWindow: NSWindow? { NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.hasPrefix(ContactsView.windowID) == true } }

    private static func contactsWindow(model: AppModel, contacts: ContactsModel, mailbox: FakeConnector.Mailbox) async {
        guard let main = mainWindow, let session = model.session, let event = key(20, "3", [.command, .option], in: main) else { return check("contacts: open", false) }
        main.makeKeyAndOrderFront(nil)
        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
        guard await wait(seconds: 5, { contactsNSWindow != nil }), let window = contactsNSWindow else { return check("contacts: opens with ⌥⌘3", false) }
        check("contacts: opens with ⌥⌘3", true)
        await pause()
        if mailbox.contacts != nil {
            // The second demo mailbox has one more person of each kind.
            let more = model.sessions.count > 1 ? 1 : 0
            let isThere = await wait(seconds: 10) { contacts.saved.count == 5 + more && contacts.collected.count == 2 + more }
            check("contacts: the server's, each person once", isThere, "saved=\(contacts.saved.count) collected=\(contacts.collected.count)")
            if let known = contacts.people.first(where: { $0.name == "Priya Raman" }) { contacts.selection = known.id }
            _ = await wait(seconds: 5) { contacts.person.conversations != nil }
        } else {
            check("contacts: none at first", contacts.people.isEmpty)
            snapshotWindows(named: "identities-contacts-empty")
        }
        await pause()
        snapshotWindows(named: "identities-contacts")
        await snapshotDark(named: "identities-contacts-dark")

        // A contact made here: somebody who has written, so there are conversations.
        contacts.create(in: session.accountID)
        _ = await wait(seconds: 3) { window.attachedSheet != nil }
        await pause()
        snapshotWindows(named: "identities-contact-new")
        var form = ContactForm(contact: nil, account: session.accountID, name: "Debug Asker", emails: "not an address")
        let isRefused = await !contacts.save(form) && contacts.form?.problem != nil
        form.emails = "Asker@debug.example\nasker@home.example"
        form.note = "Met at the debug table."
        let isSaved = await contacts.save(form)
        let isShown = await wait(seconds: 5) { contacts.selected?.name == "Debug Asker" && contacts.person.conversations?.isEmpty == false && window.attachedSheet == nil }
        check("contacts: a new one, with its conversations", isRefused && isSaved && isShown, "conversations=\(contacts.person.conversations?.count ?? -1)")

        model.setVIP(contacts.selected?.emails ?? [], true)
        let isVIP = await wait(seconds: 3) { model.sessions.allSatisfy { $0.isVIP(EmailAddress(email: "asker@debug.example")) } }
        check("contacts: Make VIP, in every mailbox", isVIP)
        await pause()
        snapshotWindows(named: "identities-contact-card")
        model.setVIP(contacts.selected?.emails ?? [], false)

        contacts.query = "debug table"
        let isFound = contacts.saved.map(\.displayName) == ["Debug Asker"] && contacts.collected.isEmpty
        contacts.query = "nobody at all"
        let isEmpty = contacts.saved.isEmpty && contacts.selected == nil
        contacts.query = ""
        check("contacts: search", isFound && isEmpty)

        // Suggestions know them in every mailbox, and Smart Inbox trusts them.
        let suggested = await wait(seconds: 10) { model.sessions.allSatisfy { $0.directory.suggest("Debug As").first?.name == "Debug Asker" } }
        check("contacts: suggested in To", suggested && session.directory.suggest("asker").count == 2, "\(session.directory.suggest("asker").map(\.email))")
        _ = try? await mailbox.backend.deliver(from: EmailAddress(email: "asker@home.example"), subject: "Debug known sender")
        func section() -> ListSection.Kind? { session.messageList.sections.first { $0.rows.contains { $0.subject == "Debug known sender" } }?.kind }
        let isAmongPeople = await wait(seconds: 20) { section() == .people }
        check("contacts: mail from a contact is among people", isAmongPeople, "\(String(describing: section()))")

        if let selected = contacts.people.first(where: { $0.name == "Debug Asker" }) {
            contacts.selection = selected.id
            _ = await wait(seconds: 5) { contacts.person.conversations?.isEmpty == false }
            if let conversation = contacts.person.conversations?.first {
                model.open(conversation)
                check("contacts: opens a conversation", await wait(seconds: 5) { session.selectedMessageID == conversation.id })
            }
            contacts.remove(selected.primary)
            check("contacts: deleted", await wait(seconds: 3) { !contacts.people.contains { $0.name == "Debug Asker" } })
        }

        if let server = mailbox.contacts {
            // An edit stays here while the rest follows the server.
            if let marco = contacts.people.first(where: { $0.name == "Marco Bellini" }) {
                var form = ContactForm(editing: marco.primary)
                form.name = "Marco (debug)"
                await contacts.save(form)
                contacts.refresh()
                let isEdited = await wait(seconds: 5) { contacts.people.contains { $0.name == "Marco (debug)" && $0.primary.isEdited } }
                if let edited = contacts.people.first(where: { $0.name == "Marco (debug)" }) { contacts.restore(edited.primary) }
                check("contacts: an edit stays on this Mac and can be undone", await wait(seconds: 3) { contacts.people.contains { $0.name == "Marco Bellini" } } && isEdited)
            }
            await server.setFailure(PeopleError.accessNotGranted)
            contacts.refresh()
            let isAsking = await wait(seconds: 5) { contacts.statuses[session.accountID]?.contactsProblem == .accessNeeded }
            window.makeKeyAndOrderFront(nil)
            await pause()
            snapshotWindows(named: "identities-contacts-access")
            await server.setFailure(nil)
            contacts.refresh()
            let isWell = await wait(seconds: 5) { contacts.statuses[session.accountID].map { $0.contactsProblem == nil } == true }
            check("contacts: missing access is reported, and goes away", isAsking && isWell && !contacts.people.isEmpty)
        }
        window.close()
    }

    // MARK: - Settings

    private static func composingSettings(model: AppModel, session: MailSession, mailbox: FakeConnector.Mailbox) async {
        guard let main = mainWindow, let comma = key(43, ",", .command, in: main) else { return check("settings: open", false) }
        main.makeKeyAndOrderFront(nil)
        model.settingsPane = .composing
        _ = NSApp.mainMenu?.performKeyEquivalent(with: comma)
        guard await wait(seconds: 5, { settingsWindow != nil }), let window = settingsWindow else { return check("settings: open", false) }
        window.setContentSize(NSSize(width: 860, height: 1000))
        await pause()
        await pause()
        func editorView() -> ComposeWebView? { views(ComposeWebView.self, in: window.contentView).first }
        _ = await wait(seconds: 5) { editorView() != nil }
        // It is below the edge of the window.
        if let web = editorView() { web.scrollToVisible(web.bounds) }
        try? await Task.sleep(for: .seconds(1))
        snapshotWindows(named: "identities-settings")
        await snapshotDark(named: "identities-settings-dark")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        await pause()
        await snapshotEditor(editorView(), named: "identities-settings-dark")
        NSApp.appearance = NSAppearance(named: .aqua)

        // Typing in the editor is saved at once, without a block around it.
        let senders = session.senders
        guard let web = editorView(), let signature = senders.settings.signature(of: senders.settings.defaultIdentity) else { return check("settings: the signature editor", false) }
        _ = try? await web.callAsyncJavaScript("""
            document.querySelector('.tiptap').focus(); document.getSelection().selectAllChildren(document.querySelector('.tiptap'));
            document.getSelection().collapseToEnd(); document.execCommand('insertText', false, ' Debugged');
            """, contentWorld: .defaultClient)
        func current() -> MailSignature? { senders.settings.signatures.first { $0.id == signature.id } }
        let isTyped = await wait(seconds: 5) { current()?.html.contains("Debugged") == true }
        check("settings: a signature is edited in place", isTyped && current()?.html.contains("zest-signature") == false && current()?.isEdited == signature.isImported,
              current()?.html ?? "-")
        if signature.isImported {
            await pause()
            snapshotWindows(named: "identities-settings-edited")
            await snapshotEditor(editorView(), named: "identities-settings-edited")
            model.contacts?.refresh()
            try? await Task.sleep(for: .seconds(1))
            let isKept = current()?.html.contains("Debugged") == true
            senders.restore(signature.id)
            let isRestored = await wait(seconds: 3) { current()?.html == signature.html }
            await pause()
            let shown = (try? await editorView()?.callAsyncJavaScript("return document.querySelector('.tiptap')?.innerText ?? ''", contentWorld: .defaultClient)) as? String
            check("settings: an edited signature stays, and can go back to the server's", isKept && isRestored && shown?.contains("Debugged") == false, shown ?? "-")
        }
        window.close()

        // The one an earlier version kept in plain text.
        let old = SendersModel(store: session.store, account: session.accountID)
        var isAdopted = false
        old.start(earlier: "Old R&D\nLine two") { isAdopted = true }
        let isTaken = await wait(seconds: 3) { isAdopted && senders.settings.signature(of: senders.settings.defaultIdentity)?.html == "<p>Old R&amp;D</p><p>Line two</p>" }
        old.cancel()
        check("settings: the plain signature of an earlier version is taken over", isTaken)
    }
}
#endif
