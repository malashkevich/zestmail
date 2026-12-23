import Foundation
import Testing
import ZestCore
import ZestEngine
import ZestStore
@testable import ZestImap

/// The engine and the database over a real backend and the scripted servers.
@Suite struct EngineTests {
    @Test(arguments: [FakeImapServer.everything, FakeImapServer.condStore, FakeImapServer.plain])
    func listOpenReadArchiveSend(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let store = try Store.inMemory()
        let account = try await store.openAccount(kind: "imap", email: "me@example.com")
        var configuration = EngineConfiguration()
        configuration.prefetchCount = 0
        configuration.mailboxRefreshInterval = .zero
        configuration.retryBaseDelay = .milliseconds(20)
        configuration.retryMaxDelay = .milliseconds(200)
        configuration.undoSendDelay = .milliseconds(10)
        let engine = try await SyncEngine(store: store, account: account, backend: mailbox.backend, configuration: configuration)
        func folder(_ role: MailboxRole) async throws -> MailboxID { try #require(try await store.mailbox(of: account, role: role).fetch()).id }
        func list(_ role: MailboxRole) async throws -> [MessageRow] { try await store.messages(in: folder(role), limit: 100).fetch() }

        try await engine.start()
        try await eventually { try await store.mailbox(of: account, role: .sent).fetch() != nil }
        let inbox = try await folder(.inbox)
        try await engine.open(inbox)
        #expect(try await list(.inbox).map(\.subject) == ["Message 3", "Message 2", "Message 1"])

        let newest = try #require(try await list(.inbox).first)
        try await engine.loadBody(newest.id)
        #expect(try await store.message(newest.id).fetch() != nil)

        try await engine.perform(.setRead([newest.id], true))
        try await eventually { mailbox.imap.messages(in: "INBOX").last?.flags == ["\\Seen"] }

        try await engine.perform(.archive([newest.id]))
        try await eventually { mailbox.subjects("Archive") == ["Message 3"] }
        try await engine.refresh()
        try await engine.open(folder(.archive))
        #expect(try await list(.inbox).map(\.subject) == ["Message 2", "Message 1"])
        #expect(try await list(.archive).map(\.subject) == ["Message 3"])

        // New mail comes by itself where the server has IDLE
        mailbox.imap.add(mail("Fresh", sent: start.addingTimeInterval(900)), to: "INBOX", received: start.addingTimeInterval(900))
        if !capabilities.contains("IDLE") { try await engine.refresh() }
        try await eventually { try await list(.inbox).first?.subject == "Fresh" }

        let draft = try await engine.createDraft(DraftContent(to: [EmailAddress(email: "ann@example.com")], subject: "Reply", html: "<p>Hi</p>"))
        _ = try await engine.send(draft)
        try await eventually { mailbox.smtp.messages.count == 1 && mailbox.imap.messages(in: "Sent").count == 1 }
        try await engine.refresh()
        try await engine.open(folder(.sent))
        try await eventually { try await list(.sent).map(\.subject) == ["Reply"] }
        #expect(try await store.pendingActions(of: account).fetch().isEmpty)
        #expect(mailbox.smtp.messages.count == 1)
        await engine.stop()
    }

    /// The server took the message and the connection dropped before the answer. Some servers file a copy themselves,
    /// not necessarily in Sent.
    @Test(arguments: [nil, "Sent", "Everything"]) func lostAnswerIsNotSentAgain(_ copyIn: String?) async throws {
        let mailbox = try await Mailbox { $0.addFolder("Everything", "\\All") }
        mailbox.smtp.afterData = .drop
        let store = try Store.inMemory()
        let account = try await store.openAccount(kind: "imap", email: "me@example.com")
        var configuration = EngineConfiguration()
        configuration.prefetchCount = 0
        configuration.undoSendDelay = .zero
        configuration.sendVerifyDelay = .milliseconds(copyIn == nil ? 30 : 500)
        let engine = try await SyncEngine(store: store, account: account, backend: mailbox.backend, configuration: configuration)
        try await engine.start()
        let draft = try await engine.createDraft(DraftContent(to: [EmailAddress(email: "ann@example.com")], subject: "Once", html: "<p>Hi</p>"))
        try await engine.send(draft)
        try await eventually { mailbox.smtp.messages.count == 1 }
        if let copyIn {
            let message = try #require(mailbox.smtp.messages.first)
            mailbox.imap.add(String(decoding: message.data, as: UTF8.self), to: copyIn)
            try await eventually { try await store.draft(draft).fetch() == nil }
        } else {
            try await eventually { try await store.draft(draft).fetch()?.mayHaveBeenSent == true }
        }
        #expect(mailbox.smtp.messages.count == 1)
        await engine.stop()
    }

    /// The whole way through the real backend: an unknown outcome, "Mark as Sent" while the server refuses the copy,
    /// then once more.
    @Test func markAsSentPutsTheMessageInSent() async throws {
        let mailbox = try await Mailbox()
        mailbox.smtp.afterData = .drop
        let store = try Store.inMemory()
        let account = try await store.openAccount(kind: "imap", email: "me@example.com")
        var configuration = EngineConfiguration()
        configuration.prefetchCount = 0
        configuration.undoSendDelay = .zero
        configuration.sendVerifyDelay = .milliseconds(30)
        let engine = try await SyncEngine(store: store, account: account, backend: mailbox.backend, configuration: configuration)
        try await engine.start()
        let draft = try await engine.createDraft(DraftContent(to: [EmailAddress(email: "ann@example.com")], subject: "Once", html: "<p>Hi</p>"))
        try await engine.send(draft)
        try await eventually { try await store.draft(draft).fetch()?.mayHaveBeenSent == true }

        mailbox.imap.plan(.refuse("Over quota"), on: "APPEND")
        await #expect(throws: BackendError.self) { try await engine.markAsSent(draft) }
        #expect(try await store.draft(draft).fetch()?.mayHaveBeenSent == true && mailbox.subjects("Sent").isEmpty)

        #expect(try await engine.markAsSent(draft))
        #expect(try await store.draft(draft).fetch() == nil)
        #expect(mailbox.subjects("Sent") == ["Once"] && mailbox.smtp.messages.count == 1)
        await engine.stop()
    }
}
