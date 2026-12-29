import Foundation
import Testing
import ZestCore
import ZestMime
@testable import ZestStore
@testable import ZestEngine

private let bob = EmailAddress(name: "Bob", email: "bob@example.com")

private func harness(_ mode: ContainerKind, extra: [FakeMessage] = [], store: Store? = nil, backend: FakeBackend? = nil,
                     undo: Duration = .zero) async throws -> Harness {
    let h = try await Harness(mode, data: dataset(extra: extra), store: store, backend: backend, configure: {
        $0.undoSendDelay = undo
        $0.sendVerifyDelay = .milliseconds(30)
    })
    try await h.engine.refresh()
    try await h.engine.start()
    return h
}

private extension Harness {
    func onServer(_ role: MailboxRole, _ subject: String) async throws -> [RemoteHeader] {
        let id = try #require(await backend.mailboxID(for: role))
        return await backend.headers(in: id).filter { $0.subject == subject }
    }
    func parsed(_ header: RemoteHeader) async throws -> ParsedMessage {
        try MimeParser.parse(try await backend.fetchRaw(header.id))
    }
    func drafts() async throws -> [DraftItem] { try await store.drafts(of: account).fetch() }
    func noDrafts() async throws -> Bool { try await drafts().isEmpty }
    func newDraft(_ subject: String, to: [EmailAddress] = [bob]) async throws -> DraftID {
        let id = try await engine.createDraft()
        try await engine.saveDraft(id, DraftContent(to: to, subject: subject, html: "<p>Hello</p>"))
        return id
    }
    /// Sends a message and reads the name off the copy in Sent.
    func nameInFrom(_ subject: String, from: String? = nil) async throws -> String? {
        try await engine.send(try await engine.createDraft(DraftContent(to: [bob], subject: subject, html: "<p>Hello</p>", from: from)))
        try await eventually { try await onServer(.sent, subject).count == 1 }
        let sender = try await parsed(try #require(try await onServer(.sent, subject).first)).from.first
        #expect(sender?.email == from ?? owner.email)
        return sender?.name
    }
}

@Suite struct DraftTests {
    /// The user's second address is learned from Sent: a reply to own mail goes to the other person, not back to the user.
    @Test(arguments: modes) func replyKnowsAliases(_ mode: ContainerKind) async throws {
        let alias = EmailAddress(name: "Me", email: "Alias@example.com"), date = Date(timeIntervalSince1970: 1_700_100_000)
        let h = try await harness(mode, extra: [
            FakeMessage(key: 801, from: alias, to: [bob], subject: "From alias", text: "Hi", date: date, location: .role(.sent)),
            FakeMessage(key: 802, from: bob, to: [alias], cc: [owner, ann], subject: "To alias", text: "Hi", date: date),
        ])
        try await h.engine.open(h.mailbox(.sent).id)
        let own = try await h.engine.createDraft(.reply, to: h.known("From alias"))
        #expect(try await h.store.draft(own).fetch()?.content.to == [bob])
        let all = try await h.engine.createDraft(.replyAll, to: h.known("To alias"))
        let content = try #require(try await h.store.draft(all).fetch()).content
        #expect(content.to == [bob] && content.cc == [ann])
    }

    /// What the sent mail says is no source for the name: another app may have sent it under a name of its own.
    @Test(arguments: modes) func nameInFromIsNeverTakenFromSentMail(_ mode: ContainerKind) async throws {
        let date = Date(timeIntervalSince1970: 1_700_100_000)
        let h = try await harness(mode, extra: (0..<5).map {
            FakeMessage(key: 811 + $0, from: EmailAddress(name: "Other App Team", email: owner.email), to: [bob], subject: "Sent \($0)", text: "Hi",
                        date: date + Double($0), location: .role(.sent))
        })
        try await h.engine.open(h.mailbox(.sent).id)
        #expect(try await h.nameInFrom("Nobody") == nil)
        try await h.store.updateServerProfile(RemoteProfile(name: "Real Name"), account: h.account)
        #expect(try await h.nameInFrom("Somebody") == "Real Name")
        await h.engine.stop()
    }

    @Test(arguments: modes) func nameInFromIsTheAddressesOrTheAccounts(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let sales = "sales@example.com", plain = "plain@example.com"
        try await h.store.updateServerProfile(RemoteProfile(name: "Profile Name"), account: h.account)
        try await h.store.replaceServerIdentities([RemoteIdentity(email: owner.email, isDefault: true, isPrimary: true),
                                                   RemoteIdentity(email: sales, name: "Sales"), RemoteIdentity(email: plain)], account: h.account)
        #expect(try await h.nameInFrom("Own") == "Profile Name")
        #expect(try await h.nameInFrom("Named", from: sales) == "Sales")
        #expect(try await h.nameInFrom("Plain", from: plain) == "Profile Name")
        // Typed here: for the account, not for an address that has a name of its own.
        try await h.store.setAccountName("Typed Name", of: h.account)
        #expect(try await h.nameInFrom("Own typed") == "Typed Name")
        #expect(try await h.nameInFrom("Named typed", from: sales) == "Sales")
        #expect(try await h.nameInFrom("Plain typed", from: plain) == "Typed Name")
        await h.engine.stop()
    }

    @Test(arguments: modes) func replyLandsInThread(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let source = try await h.row("Message 3")
        let id = try await h.engine.createDraft(.reply, to: source.id)
        var content = try #require(try await h.store.draft(id).fetch()).content
        #expect(content.to == [ann] && content.subject == "Re: Message 3")
        #expect(content.quote?.contains("Text 3") == true && content.quote?.contains("Ann &lt;ann@example.com&gt; wrote:") == true)
        content.html = "<p>My answer</p>"
        try await h.engine.saveDraft(id, content)
        try await h.engine.send(id)
        try await eventually { if try await h.onServer(.sent, "Re: Message 3").count == 1 { try await h.noDrafts() } else { false } }

        let sent = try #require(try await h.onServer(.sent, "Re: Message 3").first)
        let original = try await h.remoteHeader("Message 3")
        #expect(sent.inReplyTo == original.rfcMessageID && sent.references.last == original.rfcMessageID)
        #expect(sent.threadID == original.threadID)
        let parsed = try await h.parsed(sent)
        #expect(parsed.from.first?.email == owner.email && parsed.html?.contains("My answer") == true)
        #expect(try await h.onServer(.drafts, "Re: Message 3").isEmpty)
        await h.engine.stop()
    }

    @Test(arguments: modes) func undoReturnsDraft(_ mode: ContainerKind) async throws {
        let h = try await harness(mode, undo: .seconds(60))
        let id = try await h.newDraft("Oops")
        try await h.engine.send(id)
        guard case .queued = try await h.drafts().first?.state else { Issue.record("not queued"); return }
        #expect(try await h.engine.undoSend(id))
        #expect(try await h.engine.undoSend(id) == false)
        let draft = try #require(try await h.drafts().first)
        #expect(draft.isOpen && draft.state == .editing(problem: nil) && draft.content.subject == "Oops")
        #expect(await h.backend.callCount(.send) == 0)
        await h.engine.stop()
    }

    /// The response was lost: whether or not the message was sent, the recipient sees it exactly once. Folders cannot
    /// prove that it was not sent, see `unknownOutcomeWaitsForTheUser`.
    @Test(arguments: [(ContainerKind.labels, true), (.labels, false), (.folders, true)])
    func lostAnswerNeverDuplicates(_ mode: ContainerKind, _ reached: Bool) async throws {
        let h = try await harness(mode)
        await h.backend.injectFailure(.server(status: 0, message: "lost"), for: .send, count: 1,
                                      phase: reached ? .afterEffect : .beforeEffect)
        try await h.engine.send(try await h.newDraft("Once"))
        try await eventually { try await h.drafts().isEmpty }
        #expect(try await h.onServer(.sent, "Once").count == 1)
        #expect(await h.backend.callCount(.send) == (reached ? 1 : 2))
        await h.engine.stop()
    }

    /// Without a proof that the message was not sent there is no second attempt: here the server really had not
    /// got it, but nobody can know.
    @Test(arguments: [BackendError.server(status: 0, message: "lost"), .server(status: 503, message: "")])
    func unknownOutcomeWaitsForTheUser(_ error: BackendError) async throws {
        let h = try await harness(.folders)
        await h.backend.injectFailure(error, for: .send, count: 1, phase: .beforeEffect)
        try await h.engine.send(try await h.newDraft("Maybe"))
        try await eventually { try await h.drafts().first?.mayHaveBeenSent == true }
        #expect(await h.backend.callCount(.send) == 1)
        #expect(await h.backend.callCount(.findSent) == 1)
        await h.engine.stop()
    }

    /// An SMTP server took the message and the connection dropped: there is no copy to find.
    private func unconfirmed(_ subject: String = "Once") async throws -> (Harness, DraftID) {
        let h = try await harness(.folders)
        await h.backend.setSavesSentCopies(false)
        await h.backend.injectFailure(.server(status: 0, message: "lost"), for: .send, count: 1, phase: .afterEffect)
        let id = try await h.newDraft(subject)
        try await h.engine.send(id)
        try await eventually { if case .failed = try await h.drafts().first?.state { true } else { try await h.drafts().isEmpty } }
        #expect(await h.backend.acceptedMessages().count == 1)
        let draft = try #require(try await h.drafts().first)
        #expect(draft.mayHaveBeenSent && draft.content.html == "<p>Hello</p>")
        guard case let .failed(text) = draft.state else { Issue.record("not failed"); return (h, id) }
        #expect(text.contains("may have been delivered"))
        return (h, id)
    }

    @Test func unconfirmedMessageIsNeverSentByItself() async throws {
        let (h, _) = try await unconfirmed()
        try await h.engine.refresh()
        await h.engine.networkBecameAvailable()
        try await h.engine.flushDrafts()
        await h.engine.stop()

        let next = try await harness(.folders, store: h.store, backend: h.backend)
        try await next.engine.flushDrafts()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await next.drafts().first?.mayHaveBeenSent == true)
        #expect(await h.backend.acceptedMessages().count == 1)
        #expect(await h.backend.callCount(.saveDraft) == 0)
        await next.engine.stop()
    }

    @Test func unconfirmedMessageIsSentAgainUnchanged() async throws {
        let (h, id) = try await unconfirmed()
        await h.backend.setDelay(.milliseconds(30))
        try await h.engine.sendAgain(id)
        await #expect(throws: EngineError.messageIsBeingSent) { try await h.engine.sendAgain(id) }
        try await eventually { try await h.drafts().isEmpty }
        let accepted = await h.backend.acceptedMessages()
        // The same Message-ID: the recipient's server can drop the repeat.
        #expect(accepted.count == 2 && accepted[0] == accepted[1])
        await h.engine.stop()
    }

    /// Opening the message, looking at it and closing it again is not an edit.
    @Test func unconfirmedMessageIsUnchangedAfterLooking() async throws {
        let (h, id) = try await unconfirmed()
        try await h.engine.openDraft(id)
        try await h.engine.closeDraft(id)
        try await h.engine.openDraft(id)
        try await h.engine.sendAgain(id)
        try await eventually { try await h.drafts().isEmpty }
        let accepted = await h.backend.acceptedMessages()
        #expect(accepted.count == 2 && accepted[0] == accepted[1])
        await h.engine.stop()
    }

    @Test func unconfirmedMessageCanBeEditedAndSent() async throws {
        let (h, id) = try await unconfirmed()
        try await h.engine.openDraft(id)
        var draft = try #require(try await h.drafts().first)
        // Looking is not a decision.
        #expect(draft.isOpen && draft.mayHaveBeenSent)
        try await h.engine.closeDraft(id)
        #expect(try await h.drafts().first?.mayHaveBeenSent == true)

        draft.content.html = "<p>Changed</p>"
        try await h.engine.saveDraft(id, draft.content)
        #expect(try await h.drafts().first?.content.html == "<p>Changed</p>")
        try await h.engine.sendAgain(id)
        try await eventually { try await h.drafts().isEmpty }
        let accepted = try await h.backend.acceptedMessages().map { try MimeParser.parse($0) }
        #expect(accepted.count == 2 && accepted[1].html?.contains("Changed") == true && accepted[0].messageID != accepted[1].messageID)
        await h.engine.stop()
    }

    @Test(arguments: [true, false]) func unconfirmedMessageIsResolvedWithoutSending(_ sent: Bool) async throws {
        let (h, id) = try await unconfirmed()
        if sent {
            #expect(try await h.engine.markAsSent(id))
            #expect(try await h.engine.markAsSent(id) == false)
        } else {
            try await h.engine.discardDraft(id)
        }
        #expect(try await h.drafts().isEmpty)
        #expect(await h.backend.acceptedMessages().count == 1)
        await h.engine.stop()
    }

    // MARK: The copy in Sent

    private func copying(_ mode: ContainerKind = .folders, store: Store? = nil, base: FakeBackend? = nil,
                         copyFailures: [any Error] = [], retry: Duration = .milliseconds(20)) async throws -> (Harness, HoldingBackend) {
        let backend = HoldingBackend(base ?? FakeBackend(mode: mode, dataset: dataset()))
        await backend.base.setSavesSentCopies(mode == .labels)
        await backend.failCopies(copyFailures)
        let h = try await Harness(mode, store: store, backend: backend.base, wrapping: { _ in backend }, configure: {
            $0.undoSendDelay = .zero
            $0.sendVerifyDelay = .milliseconds(30)
            $0.retryBaseDelay = retry
        })
        try await h.engine.refresh()
        try await h.engine.start()
        return (h, backend)
    }

    /// The server keeps no copies and nobody knows whether it took the message: the draft is the only copy.
    @Test(arguments: [BackendError.offline, .server(status: 500, message: "Over quota"), .server(status: 413, message: "Too large")])
    func markAsSentSavesTheCopyFirst(_ error: BackendError) async throws {
        let (h, backend) = try await copying(copyFailures: [error])
        await h.backend.injectFailure(.server(status: 0, message: "lost"), for: .send, count: 1, phase: .afterEffect)
        let id = try await h.newDraft("Only copy")
        try await h.engine.send(id)
        try await eventually { try await h.drafts().first?.mayHaveBeenSent == true }
        #expect(await backend.copyRequests == 0, "nobody has said that it was sent")

        await #expect(throws: error) { try await h.engine.markAsSent(id) }
        let draft = try #require(try await h.drafts().first)
        #expect(draft.mayHaveBeenSent && draft.content.html == "<p>Hello</p>")

        #expect(try await h.engine.markAsSent(id))
        #expect(try await h.drafts().isEmpty)
        #expect(await backend.sentCopies == h.backend.acceptedMessages(), "what was transmitted")
        await h.engine.stop()
    }

    @Test func serverThatKeepsCopiesIsNotAskedToSaveThem() async throws {
        let (h, backend) = try await copying(.labels)
        try await h.engine.send(try await h.newDraft("Plain"))
        try await eventually { try await h.drafts().isEmpty }
        try await h.engine.flushDrafts()
        #expect(await backend.copyRequests == 0)
        await h.engine.stop()
    }

    /// The message went out but the server does not take the copy: for the user it is sent, and the copy is saved
    /// later without holding up other messages.
    @Test func refusedCopyIsSavedLater() async throws {
        let refusal = BackendError.server(status: 500, message: "Over quota")
        let (h, backend) = try await copying(copyFailures: [refusal, refusal])
        try await h.engine.send(try await h.newDraft("First"))
        try await h.engine.send(try await h.newDraft("Second"))
        try await eventually { await backend.sentCopies.count == 2 }
        try await eventually { try await h.store.nextDraftWorkDate(account: h.account, verifyDelay: .zero) == nil }
        #expect(try await h.drafts().isEmpty)
        #expect(await h.backend.acceptedMessages().count == 2)
        #expect(await Set(backend.sentCopies) == Set(h.backend.acceptedMessages()))
        await h.engine.stop()
    }

    /// Also when the message was a draft on the server: deleting that one must not take the file along.
    @Test(arguments: [false, true]) func copySurvivesQuitting(_ hasServerDraft: Bool) async throws {
        let failures = Array(repeating: BackendError.server(status: 500, message: "") as any Error, count: 50)
        let (h, first) = try await copying(copyFailures: failures, retry: .milliseconds(200))
        var id = try await h.newDraft("Kept")
        if hasServerDraft {
            try await h.engine.closeDraft(id)
            _ = try await h.engine.open(h.mailbox(.drafts).id)
            try await eventually { if try await h.noDrafts() { try await h.subjects(.drafts) == ["Kept"] } else { false } }
            id = try await h.engine.editDraft(try await h.row("Kept", in: .drafts).id)
        }
        try await h.engine.send(id)
        try await eventually { await first.copyRequests > 0 }
        try await eventually { try await h.onServer(.drafts, "Kept").isEmpty }
        #expect(try await h.drafts().isEmpty)
        #expect(try await h.store.pendingSentCopyCount(of: h.account).fetch() == 1)
        #expect(try await h.store.pendingSentCopyCount(of: AccountID(rawValue: h.account.rawValue + 1)).fetch() == 0)
        await h.engine.stop()
        #expect(await first.sentCopies.isEmpty)

        let (next, second) = try await copying(store: h.store, base: h.backend)
        try await eventually { await second.sentCopies.count == 1 }
        try await eventually { try await h.store.nextDraftWorkDate(account: h.account, verifyDelay: .zero) == nil }
        #expect(await second.sentCopies == h.backend.acceptedMessages())
        #expect(try await h.store.pendingSentCopyCount(of: h.account).fetch() == 0)
        #expect(await h.backend.callCount(.send) == 1)
        await next.engine.stop()
    }

    /// Whatever happens to the repeat, the first attempt may still have reached the recipient.
    @Test func repeatDoesNotHideTheFirstAttempt() async throws {
        let (h, id) = try await unconfirmed()
        await h.backend.injectFailure(.server(status: 400, message: "Refused"), for: .send, count: 1, phase: .beforeEffect)
        try await h.engine.sendAgain(id)
        try await eventually {
            guard let draft = try await h.drafts().first, case let .failed(text) = draft.state else { return false }
            return draft.mayHaveBeenSent && text.contains("Refused")
        }
        await h.engine.stop()

        let slow = try await harness(.folders, store: h.store, backend: h.backend, undo: .seconds(60))
        try await slow.engine.sendAgain(id)
        #expect(try await slow.engine.undoSend(id))
        #expect(try await slow.drafts().first?.mayHaveBeenSent == true)
        await slow.engine.stop()
    }

    @Test func ordinaryDraftCannotBeMarkedAsSent() async throws {
        let h = try await harness(.folders)
        let id = try await h.newDraft("Mine")
        #expect(try await h.engine.markAsSent(id) == false)
        #expect(try await h.drafts().first?.content.subject == "Mine")
        await h.engine.stop()
    }

    /// The server refuses to search: the message must not stay "checking" forever.
    @Test func refusedCheckEndsToo() async throws {
        let h = try await harness(.folders)
        await h.backend.injectFailure(.server(status: 0, message: "lost"), for: .send, count: 1, phase: .afterEffect)
        await h.backend.setPersistentFailure(.server(status: 500, message: "No search"), for: [.findSent])
        try await h.engine.send(try await h.newDraft("Maybe"))
        try await eventually { try await h.drafts().first?.mayHaveBeenSent == true }
        #expect(await h.backend.callCount(.send) == 1)
        await h.engine.stop()
    }

    /// The backend knows that nothing was transmitted: retried by itself in both modes, a limited number of times.
    @Test(arguments: modes, [2, 3]) func definitelyUnsentIsRetried(_ mode: ContainerKind, _ failures: Int) async throws {
        let backend = HoldingBackend(FakeBackend(mode: mode, dataset: dataset()))
        let h = try await Harness(mode, backend: backend.base, wrapping: { _ in backend }, configure: {
            $0.undoSendDelay = .zero
            $0.sendVerifyDelay = .milliseconds(30)
        })
        try await h.engine.refresh()
        try await h.engine.start()
        await backend.failSends(Array(repeating: NotSentError(message: "No TLS"), count: failures))
        try await h.engine.send(try await h.newDraft("Later"))
        if failures == 2 {
            try await eventually { try await h.drafts().isEmpty }
            #expect(await h.backend.acceptedMessages().count == 1)
        } else {
            try await eventually { try await h.drafts().first?.state == .failed("No TLS") }
            #expect(try await h.drafts().first?.mayHaveBeenSent == false)
            #expect(await h.backend.acceptedMessages().isEmpty)
        }
        #expect(await h.backend.callCount(.findSent) == 0)
        await h.engine.stop()
    }

    @Test func givesUpAndKeepsMessage() async throws {
        let h = try await harness(.labels)
        await h.backend.injectFailure(.server(status: 503, message: ""), for: .send, count: 10, phase: .beforeEffect)
        let id = try await h.newDraft("Never")
        try await h.engine.send(id)
        try await eventually { if case .failed = try await h.drafts().first?.state { true } else { false } }
        #expect(await h.backend.callCount(.send) == 3)
        // The user opens it and sends it again.
        await h.backend.clearFailures()
        try await h.engine.openDraft(id)
        #expect(try await h.drafts().first?.content.html == "<p>Hello</p>")
        try await h.engine.send(id)
        try await eventually { try await h.drafts().isEmpty }
        #expect(try await h.onServer(.sent, "Never").count == 1)
        await h.engine.stop()
    }

    /// The app was closed in the middle of sending: by the time of the crash the message had already been sent,
    /// or not yet.
    @Test(arguments: modes, [true, false]) func survivesCrashWhileSending(_ mode: ContainerKind, _ reached: Bool) async throws {
        let h = try await harness(mode, undo: .seconds(60))
        try await h.engine.send(try await h.newDraft("Crash"))
        await h.engine.stop()
        try await h.store.sendOutgoingNow(account: h.account)
        guard case let .send(item) = try await h.store.takeDraftWork(account: h.account, verifyDelay: .zero) else {
            Issue.record("nothing to send"); return
        }
        if reached { _ = try await h.backend.send(try Data(contentsOf: item.rfc822URL), replyingTo: nil) }

        let next = try await harness(mode, store: h.store, backend: h.backend)
        if mode == .folders, !reached {
            try await eventually { try await next.drafts().first?.mayHaveBeenSent == true }
            #expect(await h.backend.acceptedMessages().isEmpty)
        } else {
            try await eventually { try await next.drafts().isEmpty }
            #expect(try await next.onServer(.sent, "Crash").count == 1)
        }
        await next.engine.stop()
    }

    /// Stopping cancels the send. How it ended is written down all the same: "sending" would mean an unknown outcome.
    @Test(arguments: modes) func stopWhileSendingIsRecorded(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let id = try await h.newDraft("Stopped")
        await h.backend.setDelay(.seconds(60))
        try await h.engine.send(id)
        try await eventually { try await h.drafts().first?.state == .sending }
        await h.engine.stop()
        #expect(try await h.drafts().first?.state == .checking)
    }

    @Test(arguments: modes) func offlineMessageGoesOutLater(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        await h.backend.setPersistentFailure(.offline)
        try await h.engine.send(try await h.newDraft("Later"))
        // The status changes before the message returns to the queue.
        try await eventually("not queued") {
            guard h.engine.status.connection == .offline, case .queued = try await h.drafts().first?.state else { return false }
            return true
        }
        await h.backend.clearFailures()
        try await eventually { if try await h.onServer(.sent, "Later").count == 1 { try await h.noDrafts() } else { false } }
        await h.engine.stop()
    }

    @Test(arguments: modes) func rejectionIsShown(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        await h.backend.injectFailure(.server(status: 400, message: "Bad recipient"), for: .send, count: 1, phase: .beforeEffect)
        try await h.engine.send(try await h.newDraft("Rejected"))
        try await eventually {
            if case let .failed(text) = try await h.drafts().first?.state { text.contains("Bad recipient") } else { false }
        }
        #expect(await h.backend.callCount(.send) == 1)
        await h.engine.stop()
    }

    @Test(arguments: modes) func draftTravelsToServerAndBack(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let file = temporaryDirectory()
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file) }
        let url = file.appending(path: "Отчёт.txt")
        try Data("report".utf8).write(to: url)

        let id = try await h.engine.createDraft()
        try await h.engine.attach([url], to: id) { _ in "text/plain" }
        try await h.engine.saveDraft(id, DraftContent(to: [bob], bcc: [ann], subject: "Plan", html: "<p>One</p>"))
        #expect(await h.backend.callCount(.saveDraft) == 0) // the server is left alone while the window is open
        try await h.engine.closeDraft(id)
        _ = try await h.engine.open(h.mailbox(.drafts).id)
        try await eventually { if try await h.noDrafts() { try await h.subjects(.drafts) == ["Plan"] } else { false } }

        // Opened from the server, changed nothing, closed: nothing happened.
        var row = try await h.row("Plan", in: .drafts)
        try await h.engine.closeDraft(try await h.engine.editDraft(row.id))
        #expect(try await h.drafts().isEmpty)

        let again = try await h.engine.editDraft(row.id)
        #expect(try await h.engine.editDraft(row.id) == again)
        var draft = try #require(try await h.drafts().first)
        #expect(draft.content.bcc.map(\.email) == [ann.email] && draft.content.html.contains("One"))
        #expect(draft.attachments.map(\.filename) == ["Отчёт.txt"])
        #expect(try Data(contentsOf: draft.attachments[0].fileURL) == Data("report".utf8))
        draft.content.html = "<p>Two</p>"
        try await h.engine.saveDraft(again, draft.content)
        try await h.engine.closeDraft(again)
        try await eventually {
            guard try await h.drafts().isEmpty, let header = try await h.onServer(.drafts, "Plan").first else { return false }
            return try await h.parsed(header).html?.contains("Two") == true
        }
        #expect(try await h.onServer(.drafts, "Plan").count == 1)

        // Sending removes the draft from the server.
        try await h.engine.refresh()
        row = try await h.row("Plan", in: .drafts)
        try await h.engine.send(try await h.engine.editDraft(row.id))
        try await eventually { if try await h.noDrafts() { try await h.onServer(.drafts, "Plan").isEmpty } else { false } }
        let sent = try #require(try await h.onServer(.sent, "Plan").first)
        #expect(try await h.parsed(sent).attachments.map(\.data) == [Data("report".utf8)])
        await h.engine.stop()
    }

    @Test(arguments: modes) func discardRemovesServerDraft(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.engine.closeDraft(try await h.newDraft("Trash me"))
        _ = try await h.engine.open(h.mailbox(.drafts).id)
        try await eventually { if try await h.noDrafts() { try await h.subjects(.drafts) == ["Trash me"] } else { false } }
        try await h.engine.discardDraft(try await h.engine.editDraft(try await h.row("Trash me", in: .drafts).id))
        try await eventually { if try await h.onServer(.drafts, "Trash me").isEmpty { try await h.subjects(.drafts).isEmpty } else { false } }

        try await h.engine.closeDraft(try await h.engine.createDraft()) // an empty message leaves no traces
        #expect(try await h.drafts().isEmpty)
        await h.engine.stop()
    }

    @Test func invalidMessagesAreRefused() async throws {
        let h = try await harness(.labels)
        await #expect(throws: EngineError.noRecipients) { try await h.engine.send(try await h.newDraft("x", to: [])) }
        await #expect(throws: EngineError.invalidAddress("bob")) {
            try await h.engine.send(try await h.newDraft("x", to: [EmailAddress(email: "bob")]))
        }
        #expect(await h.backend.callCount(.send) == 0)
        await h.engine.stop()
    }

    // MARK: - To whom and what

    private func message(from: ParsedAddress, to: [String] = [], cc: [String] = [], replyTo: [String] = []) -> ParsedMessage {
        var message = ParsedMessage(subject: "RE: Hi", from: [from], to: to.map { ParsedAddress(email: $0) },
                                    cc: cc.map { ParsedAddress(email: $0) }, messageID: "m@x", inReplyTo: "p@x", text: "body")
        message.replyTo = replyTo.map { ParsedAddress(email: $0) }
        return message
    }
    private func recipients(_ kind: ReplyKind, _ message: ParsedMessage) -> [[String]] {
        let content = DraftBuilder.content(kind, to: message, threadID: nil, own: ["Me@example.com"])
        return [content.to.map(\.email), content.cc.map(\.email)]
    }

    @Test func recipientsOfReplies() {
        let incoming = message(from: ParsedAddress(email: "ann@x.com"), to: ["me@example.com", "bob@x.com"], cc: ["ANN@x.com", "eve@x.com"])
        #expect(recipients(.reply, incoming) == [["ann@x.com"], []])
        #expect(recipients(.replyAll, incoming) == [["ann@x.com"], ["bob@x.com", "eve@x.com"]])
        #expect(recipients(.forward, incoming) == [[], []])
        #expect(recipients(.reply, message(from: ParsedAddress(email: "ann@x.com"), replyTo: ["list@x.com"])) == [["list@x.com"], []])
        let own = message(from: ParsedAddress(email: "me@example.com"), to: ["bob@x.com"], cc: ["eve@x.com"])
        #expect(recipients(.reply, own) == [["bob@x.com"], []])
        #expect(recipients(.replyAll, own) == [["bob@x.com"], ["eve@x.com"]])

        let reply = DraftBuilder.content(.reply, to: incoming, threadID: nil, own: ["me@example.com"])
        #expect(reply.subject == "RE: Hi" && reply.inReplyTo == "m@x" && reply.references == ["p@x", "m@x"])
        let forward = DraftBuilder.content(.forward, to: incoming, threadID: nil, own: ["me@example.com"])
        #expect(forward.subject == "Fwd: RE: Hi" && forward.inReplyTo == nil && forward.quote?.contains("Forwarded message") == true)
    }

    /// The delay the caller asks for wins over the configuration.
    @Test func undoDelayOfOneMessage() async throws {
        let h = try await harness(.labels, undo: .zero)
        let id = try await h.newDraft("Patient")
        let until = try await h.engine.send(id, undoDelay: .seconds(20))
        #expect((15...20.5).contains(until.timeIntervalSinceNow))
        #expect(try await h.engine.undoSend(id))
    }

    @Test func addressParsing() {
        #expect(EmailAddress.parseList("Ann <ann@x.com>, \"Lee, Bob\" <bob@x.com>; c@x.com\nd@x.com, ")
            == [EmailAddress(name: "Ann", email: "ann@x.com"), EmailAddress(name: "Lee, Bob", email: "bob@x.com"),
                EmailAddress(email: "c@x.com"), EmailAddress(email: "d@x.com")])
        #expect(["a@b.co", "a+b@sub.example.com"].allSatisfy { EmailAddress(email: $0).isValid })
        #expect(!["", "a", "a@b", "a@b..c", "a b@c.de", "a@b.c>", "я@b.co", "a@@b.co"].contains { EmailAddress(email: $0).isValid })
    }
}
