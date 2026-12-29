import Foundation
import Testing
import ZestCore
import ZestMime
@testable import ZestStore
@testable import ZestEngine

private let bob = EmailAddress(name: "Bob", email: "bob@example.com")
private let sales = EmailAddress(name: "Sales", email: "sales@example.com")
private let date = Date(timeIntervalSince1970: 1_700_100_000)

private func harness(_ mode: ContainerKind, extra: [FakeMessage] = [], undo: Duration = .zero) async throws -> Harness {
    let h = try await Harness(mode, data: dataset(extra: extra), configure: { $0.undoSendDelay = undo })
    try await h.engine.refresh()
    try await h.engine.start()
    return h
}

private extension Harness {
    func content(_ id: DraftID) async throws -> DraftContent { try #require(try await store.draft(id).fetch()).content }
    func sent(_ subject: String) async throws -> ParsedMessage {
        let sent = try #require(await backend.mailboxID(for: .sent))
        try await eventually("sent \(subject)") { await backend.headers(in: sent).contains { $0.subject == subject } }
        let header = try #require(await backend.headers(in: sent).first { $0.subject == subject })
        return try MimeParser.parse(try await backend.fetchRaw(header.id))
    }
}

@Suite struct IdentityTests {
    @Test(arguments: modes) func replyGoesOutFromTheAddressTheMessageCameTo(_ mode: ContainerKind) async throws {
        let h = try await harness(mode, extra: [
            FakeMessage(key: 801, from: bob, to: [ann], cc: [EmailAddress(email: "SALES@example.com")], subject: "To sales", text: "Hi", date: date),
            FakeMessage(key: 802, from: sales, to: [bob], subject: "By sales", text: "Hi", date: date, location: .role(.sent)),
            FakeMessage(key: 803, from: bob, to: [EmailAddress(email: "list@example.org")], subject: "To a list", text: "Hi", date: date),
        ])
        try await h.engine.open(h.mailbox(.sent).id)
        try await h.store.addIdentity(name: "Sales Team", email: sales.email, account: h.account)
        for (kind, subject, expected) in [(ReplyKind.reply, "To sales", sales.email), (.forward, "To sales", sales.email), (.reply, "By sales", sales.email),
                                          (.reply, "To a list", owner.email), (.reply, "Message 3", owner.email)] {
            let draft = try await h.engine.createDraft(kind, to: h.known(subject))
            #expect(try await h.content(draft).from == expected, "\(kind) \(subject)")
            if subject == "By sales" { #expect(try await h.content(draft).to == [bob]) }
        }
        let all = try await h.engine.createDraft(.replyAll, to: h.known("To sales"))
        #expect(try await h.content(all).cc == [ann])

        let reply = try await h.engine.createDraft(.reply, to: h.known("To sales"))
        try await h.engine.send(reply)
        let sent = try await h.sent("Re: To sales")
        #expect(sent.from == [ParsedAddress(name: "Sales Team", email: sales.email)])
        await h.engine.stop()
    }

    @Test(arguments: modes) func newMessageUsesTheDefaultAddress(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.store.replaceServerIdentities([
            RemoteIdentity(email: owner.email, name: "Me Myself", isPrimary: true),
            RemoteIdentity(email: sales.email, replyTo: "desk@example.com", isDefault: true),
        ], account: h.account)
        let id = try await h.engine.createDraft(DraftContent(to: [bob], subject: "New"))
        #expect(try await h.content(id).from == sales.email)
        try await h.engine.send(id)
        let sent = try await h.sent("New")
        // Without a name of its own the address goes with the name of the account.
        #expect(sent.from == [ParsedAddress(name: "Me Myself", email: sales.email)] && sent.replyTo.map(\.email) == ["desk@example.com"])
        await h.engine.stop()
    }

    @Test(arguments: modes) func aRemovedAddressIsNotReplacedSilently(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let identity = try await h.store.addIdentity(name: nil, email: sales.email, account: h.account)
        let id = try await h.engine.createDraft(DraftContent(to: [bob], subject: "Gone", from: sales.email))
        try await h.store.removeIdentity(identity)
        await #expect(throws: EngineError.identityUnavailable(sales.email)) { try await h.engine.send(id) }
        #expect(await h.backend.callCount(.send) == 0)
        await h.engine.stop()
    }

    @Test(arguments: modes) func aDraftFromTheServerKeepsItsAddress(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.store.addIdentity(name: "Sales", email: sales.email, account: h.account)
        let id = try await h.engine.createDraft(DraftContent(to: [bob], subject: "Later", from: sales.email))
        var content = try await h.content(id)
        content.html = "<p>Hi</p>"
        try await h.engine.saveDraft(id, content)
        try await h.engine.closeDraft(id)
        try await eventually { try await h.store.drafts(of: h.account).fetch().isEmpty }
        try await h.engine.open(h.mailbox(.drafts).id)
        try await eventually { try await h.subjects(.drafts).contains("Later") }
        let again = try await h.engine.editDraft(try await h.row("Later", in: .drafts).id)
        #expect(try await h.content(again).from == sales.email)
        await h.engine.stop()
    }

    @Test(arguments: modes) func signatureStartsTheMessage(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let html = "<p>Me &amp; Co</p><p><img src=\"https://example.com/logo.png\"></p>"
        let main = try await h.store.addSignature(name: "Main", html: html, account: h.account, isDefault: true)
        let signed = try await h.engine.createDraft(signed: true)
        let content = try await h.content(signed)
        #expect(content.html == MessageSignature.body(html) && content.signatureID == main && content.isBlank)
        // Nothing was written: nothing to keep.
        try await h.engine.closeDraft(signed)
        #expect(try await h.store.drafts(of: h.account).fetch().isEmpty)

        let reply = try await h.engine.createDraft(.reply, to: h.row("Message 3").id, signed: true)
        let answer = try await h.content(reply)
        #expect(answer.html == MessageSignature.body(html) && answer.quote?.contains("Text 3") == true && !answer.isBlank)
        let unsigned = try await h.engine.createDraft()
        #expect(try await h.content(unsigned).html.isEmpty)
        // Text that is there already stays as it is.
        let written = try await h.engine.createDraft(DraftContent(html: "<p>Hi</p>"), signed: true)
        #expect(try await h.content(written).html == "<p>Hi</p>")
        // Another address, another signature.
        let identity = try await h.store.addIdentity(name: nil, email: sales.email, account: h.account)
        let short = try await h.store.addSignature(name: "Short", html: "<p>S</p>", account: h.account)
        try await h.store.setSignature(.chosen(short), of: identity)
        let other = try await h.engine.createDraft(DraftContent(from: sales.email), signed: true)
        #expect(try await h.content(other).signatureID == short)
        await h.engine.stop()
    }

    /// Which signature a draft has is not written in the message, so it is found by what it says.
    @Test(arguments: modes) func theSignatureOfADraftIsRecognized(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        let html = "<p>Me &amp; Co</p><p><a href=\"https://example.com\">example.com</a></p>"
        try await h.store.addSignature(name: "Short", html: "<p>Me</p>", account: h.account)
        let main = try await h.store.addSignature(name: "Main", html: html, account: h.account, isDefault: true)
        let id = try await h.engine.createDraft(DraftContent(to: [bob], subject: "Signed"), signed: true)
        var written = try await h.content(id)
        written.html = "<p>Hi</p>" + written.html
        try await h.engine.saveDraft(id, written)
        try await h.engine.closeDraft(id)
        try await eventually { try await h.store.drafts(of: h.account).fetch().isEmpty }
        try await h.engine.open(h.mailbox(.drafts).id)
        try await eventually { try await h.subjects(.drafts).contains("Signed") }
        let again = try await h.engine.editDraft(try await h.row("Signed", in: .drafts).id)
        let signatures = try await h.store.senders(of: h.account).fetch().signatures
        let content = try await h.content(again)
        #expect(content.signatureID == nil && content.recognizingSignature(among: signatures).signatureID == main)
        // The signature has been changed since, and there is none.
        #expect(content.recognizingSignature(among: []).signatureID == nil)
        #expect(DraftContent(html: "<p>Me</p>").recognizingSignature(among: signatures).signatureID == nil)
        await h.engine.stop()
    }

    @Test func aPlainSignatureOfAnOldDraftCanBeReplaced() {
        var old = DraftContent(html: "<p>Hi</p><p></p><p>Me</p><p>Boss</p>")
        old.signature = "Me\nBoss"
        let same = MailSignature(id: SignatureID(rawValue: 3), name: "Main", html: "<p>Me</p><p>Boss</p>", isImported: false, isEdited: false)
        let marked = old.recognizingSignature(among: [same])
        #expect(marked.html == "<p>Hi</p><p></p><div class=\"zest-signature\"><p>Me</p><p>Boss</p></div>" && marked.signatureID == same.id)
        old.html = "<p>Me, the Boss</p>"
        #expect(old.recognizingSignature(among: [same]) == old)
    }

    /// Drafts written by earlier versions have neither an address nor an HTML signature.
    @Test func oldDraftsStillWork() async throws {
        let h = try await harness(.labels)
        var old = DraftContent(html: "<p></p><p></p><p>Me</p>")
        old.signature = "Me"
        #expect(old.isBlank)
        old.to = [bob]; old.subject = "Old"
        let id = try await h.store.createDraft(old, account: h.account)
        try await h.engine.send(id)
        #expect(try await h.sent("Old").from.first?.email == owner.email)
        await h.engine.stop()
    }
}

@Suite struct SendAndArchiveTests {
    private static let thread = [
        FakeMessage(key: 901, from: bob, to: [owner], subject: "Plan", text: "One", date: date),
        FakeMessage(key: 902, from: bob, to: [owner], subject: "Re: Plan", text: "Two", date: date.addingTimeInterval(60), replyTo: 901),
    ]

    @Test(arguments: modes) func sendingArchivesTheConversation(_ mode: ContainerKind) async throws {
        let h = try await harness(mode, extra: Self.thread)
        let id = try await h.engine.createDraft(.reply, to: h.known("Re: Plan"))
        try await h.engine.send(id, archiving: true)
        #expect(try await !h.subjects().contains { $0.contains("Plan") })
        _ = try await h.sent("Re: Plan")
        try await eventually { try await h.isOnServer("Plan", in: .inbox) == false }
        #expect(try await h.subjects().count == 6)
        await h.engine.stop()
    }

    @Test(arguments: modes, [false, true]) func undoBringsTheConversationBack(_ mode: ContainerKind, _ hasReached: Bool) async throws {
        let h = try await harness(mode, extra: Self.thread, undo: .seconds(60))
        let id = try await h.engine.createDraft(.reply, to: h.known("Re: Plan"))
        try await h.engine.send(id, archiving: true)
        #expect(try await !h.subjects().contains("Plan"))
        if hasReached { try await h.engine.sendPendingActions(); #expect(try await !h.isOnServer("Plan", in: .inbox)) }
        #expect(try await h.engine.undoSend(id))
        #expect(try await Set(h.subjects()).isSuperset(of: ["Plan", "Re: Plan"]))
        #expect(try await h.content(id).archived == nil)
        try await h.engine.sendPendingActions()
        try await h.engine.refresh()
        #expect(try await h.isOnServer("Plan", in: .inbox))
        #expect(try await h.isOnServer("Re: Plan", in: .inbox))
        #expect(await h.backend.callCount(.send) == 0)
        await h.engine.stop()
    }

    /// Opening a message that waits to be sent takes it back too.
    @Test(arguments: modes) func openingTheMessageBringsTheConversationBack(_ mode: ContainerKind) async throws {
        let h = try await harness(mode, extra: Self.thread, undo: .seconds(60))
        let id = try await h.engine.createDraft(.reply, to: h.known("Plan"))
        try await h.engine.send(id, archiving: true)
        try await h.engine.openDraft(id)
        #expect(try await h.subjects().contains("Plan"))
        await h.engine.stop()
    }

    @Test(arguments: modes) func mailFiledElsewhereStaysThere(_ mode: ContainerKind) async throws {
        let h = try await harness(mode, undo: .seconds(60))
        let work = try await h.mailbox(named: "Work").id
        try await h.engine.open(work)
        let filed = try #require(try await h.store.messages(in: work, limit: 10).fetch().first)
        let id = try await h.engine.createDraft(.reply, to: filed.id)
        try await h.engine.send(id, archiving: true)
        #expect(try await h.store.messages(in: work, limit: 10).fetch().map(\.id) == [filed.id])
        #expect(try await h.content(id).archived == nil)
        await h.engine.stop()
    }
}

@Suite struct PeopleEngineTests {
    private func person(_ id: String, _ name: String, _ email: String) -> RemoteContact { RemoteContact(id: .init(id), name: name, emails: [email]) }

    @Test(arguments: modes) func contactsFollowTheServer(_ mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        let server = FakeContactsBackend(saved: [person("1", "Ann", "ann@example.com"), person("2", "Bob", "bob@example.com")],
                                         other: [person("1", "News", "news@example.com")])
        let engine = PeopleEngine(store: h.store, account: h.account, identities: nil, contacts: server)
        func names() async throws -> [String?] { try await h.store.contacts().fetch().map(\.name) }
        await engine.refresh()
        #expect(try await names() == ["Ann", "Bob", "News"] && engine.status.contactsProblem == nil && engine.status.lastSyncedAt != nil)

        await server.save(person("3", "Eve", "eve@example.com"))
        await server.remove(.init("1"))
        await engine.refresh()
        #expect(try await names() == ["Bob", "News", "Eve"])
        #expect(await server.requests.map(\.isFull) == [true, true, false, false])

        // The token is a week old: whatever was deleted meanwhile is found by a full read.
        await server.remove(.init("2"))
        await server.expireCursors()
        await engine.refresh()
        #expect(try await names() == ["News", "Eve"] && engine.status.contactsProblem == nil)
        #expect(await server.requests.suffix(4).map(\.isFull) == [false, true, false, true])
        await engine.refresh()
        #expect(await server.requests.suffix(2).map(\.isFull) == [false, false])
    }

    @Test(arguments: modes) func missingAccessDoesNotStopTheAddresses(_ mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        let contacts = FakeContactsBackend(saved: [person("1", "Ann", "ann@example.com")])
        let identities = FakeIdentityBackend([RemoteIdentity(email: owner.email, isDefault: true, isPrimary: true,
                                                             signatureHTML: "<b>Me</b><script>x</script>")])
        let engine = PeopleEngine(store: h.store, account: h.account, identities: identities, contacts: contacts)
        await contacts.setFailure(PeopleError.accessNotGranted)
        await engine.refresh()
        #expect(engine.status.contactsProblem == .accessNeeded && engine.status.identitiesProblem == nil)
        #expect(try await h.store.senders(of: h.account).fetch().signatures.map(\.html) == ["<b>Me</b>"])
        await contacts.setFailure(nil)
        await engine.refresh()
        #expect(engine.status.contactsProblem == nil)
        #expect(try await h.store.contacts().fetch().count == 1)
        // A failure keeps what is there.
        await contacts.setFailure(BackendError.offline)
        await engine.refresh()
        #expect(engine.status.contactsProblem == .offline)
        #expect(try await h.store.contacts().fetch().count == 1)
    }

    @Test(arguments: modes) func profileFollowsTheServerAndFailsQuietly(_ mode: ContainerKind) async throws {
        let h = try await Harness(mode), photo = URL(string: "https://photos.example/me")
        let server = FakeProfileBackend(RemoteProfile(name: "Me Myself", photoURL: photo))
        let engine = PeopleEngine(store: h.store, account: h.account, identities: nil, profile: server, contacts: nil)
        func profile() async throws -> AccountProfile { try await h.store.senders(of: h.account).fetch().profile }
        await engine.refresh()
        #expect(try await profile() == AccountProfile(serverName: "Me Myself", photoURL: photo))
        // Neither a refusal nor a failure takes away what is known, and nobody hears of them.
        await server.set(nil)
        await engine.refresh()
        await server.setFailure(BackendError.server(status: 500, message: "x"))
        await engine.refresh()
        #expect(try await profile() == AccountProfile(serverName: "Me Myself", photoURL: photo))
        #expect(engine.status.identitiesProblem == nil && engine.status.contactsProblem == nil && engine.status.lastSyncedAt != nil)

        try await h.store.setAccountName("Mine", of: h.account)
        await server.setFailure(nil)
        await server.set(RemoteProfile(name: "New Name"))
        await engine.refresh()
        #expect(try await profile() == AccountProfile(ownName: "Mine", serverName: "New Name"))
    }

    /// Two accounts in one database: each engine writes only its own.
    @Test(arguments: modes) func accountsStayApart(_ mode: ContainerKind) async throws {
        let first = try await Harness(mode), second = try await Harness(mode, store: first.store, email: "two@example.com")
        let one = PeopleEngine(store: first.store, account: first.account, identities: nil, contacts: FakeContactsBackend(saved: [person("1", "Ann", "ann@example.com")]))
        let two = PeopleEngine(store: first.store, account: second.account, identities: FakeIdentityBackend([RemoteIdentity(email: "two@example.com", name: "Two")]),
                               contacts: FakeContactsBackend(saved: [person("1", "Bob", "bob@example.com")]))
        await one.refresh(); await two.refresh(); await one.refresh()
        let contacts = try await first.store.contacts().fetch()
        #expect(contacts.map(\.accountID) == [first.account, second.account] && contacts.map(\.name) == ["Ann", "Bob"])
        #expect(try await first.store.senders(of: first.account).fetch().identities.map(\.name) == [nil])
        // What the user has saved in one account counts in all of them.
        #expect(try await first.store.inboxState(of: second.account).fetch().savedContacts == ["ann@example.com", "bob@example.com"])
    }
}
