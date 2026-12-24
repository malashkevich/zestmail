import Foundation
import Testing
import ZestCore
@testable import ZestStore
@testable import ZestEngine

private let spammer = EmailAddress(name: "Offers", email: "offers@spam.example")
private let other = EmailAddress(name: "Other", email: "other@spam.example")
private let bob = EmailAddress(name: "Bob", email: "bob@example.org")
private let spamKey = SenderKey(address: spammer.email)!
private let spamDomain = SenderKey(rawValue: "@spam.example")!

private func harness(_ mode: ContainerKind, extra: [FakeMessage] = []) async throws -> Harness {
    let h = try await Harness(mode, data: dataset(extra: extra))
    try await h.engine.refresh()
    try await h.engine.open(h.archive().id)
    return h
}

private extension Harness {
    /// Everything that is queued has reached the server.
    func settle() async throws {
        try await engine.start()
        try await eventually("the queue is empty") {
            try await engine.refresh()
            return try await store.pendingActions(of: account).fetch().isEmpty
        }
    }
    func policy() async throws -> MailPolicy { try await store.mailPolicy(of: account).fetch() }
    func muted() async throws -> Set<ThreadID> { try await store.mutedThreads(of: account).fetch() }
    func screened() async throws -> [ScreenedSender] { try await store.screenedSenders(of: account).fetch() }
    func unread() async throws -> Int {
        try #require(try await store.mailboxes(of: account).fetch().first { $0.role == .inbox }).unreadCount
    }
    /// A reply to Ann's message that everybody gets.
    @discardableResult
    func reply(_ subject: String, to parent: String, recipients: [EmailAddress] = [owner, bob]) async throws -> RemoteMessageID {
        try await backend.deliver(from: ann, subject: subject, date: Date(), replyingTo: remote(parent), recipients: recipients)
    }
}

@Suite struct BlockingTests {
    @Test(arguments: modes) func newMailSkipsInbox(_ mode: ContainerKind) async throws {
        let h = try await harness(mode), new = Announcements(h.engine)
        try await h.engine.block([spamKey])
        try await h.backend.deliver(from: EmailAddress(email: "Offers@Spam.example"), subject: "Buy", date: Date())
        try await h.backend.deliver(from: other, subject: "Not blocked", date: Date())
        try await h.engine.refresh()
        #expect(try await !h.subjects().contains("Buy"))
        #expect(try await new.subjects(h) == [["Not blocked"]])
        try await h.settle()
        #expect(try await h.isOnServer("Buy", in: .trash))
        #expect(try await !h.isOnServer("Buy", in: .inbox))
        try await h.expectConverged()
    }

    /// Not even for a moment: the move is in the transaction that adds the message.
    @Test(arguments: modes) func neverAppearsInInbox(_ mode: ContainerKind) async throws {
        let h = try await harness(mode), inbox = try await h.mailbox(.inbox).id, store = h.store
        try await h.engine.block([spamKey])
        let seen = Task {
            for try await rows in store.messages(in: inbox, limit: 100).values {
                if rows.contains(where: { $0.subject == "Buy" }) { return true }
                if rows.contains(where: { $0.subject == "Last" }) { return false }
            }
            return true
        }
        try await h.backend.deliver(from: spammer, subject: "Buy", date: Date())
        try await h.engine.refresh()
        try await h.settle()
        try await h.backend.deliver(from: ann, subject: "Last", date: Date())
        try await h.engine.refresh()
        #expect(try await seen.value == false)
    }

    @Test(arguments: modes) func aDomainAndAnExceptionInJunk(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.store.setBlockedPlace(.junk, account: h.account)
        try await h.engine.block([spamDomain])
        try await h.engine.allow([SenderKey(address: other.email)!])
        try await h.backend.deliver(from: EmailAddress(email: "x@news.spam.example"), subject: "Sub", date: Date())
        try await h.backend.deliver(from: other, subject: "Allowed", date: Date())
        try await h.engine.refresh()
        try await h.settle()
        #expect(try await h.isOnServer("Sub", in: .junk))
        #expect(try await h.isOnServer("Allowed", in: .inbox))
    }

    @Test(arguments: modes) func cleaningInboxAndUndo(_ mode: ContainerKind) async throws {
        let old = Date(timeIntervalSince1970: 1_700_050_000)
        let h = try await harness(mode, extra: [
            FakeMessage(key: 901, from: spammer, to: [owner], subject: "Old 1", text: "", date: old, isRead: false),
            FakeMessage(key: 902, from: other, to: [owner], subject: "Old 2", text: "", date: old.addingTimeInterval(1)),
        ])
        let before = try await h.subjects()
        #expect(try await h.store.inboxMessages(from: [spamDomain], account: h.account).fetch().count == 2)
        #expect(try await h.store.inboxMessages(from: [spamKey], account: h.account).fetch() == [h.known("Old 1")])

        // Without cleaning, what is here stays.
        try await h.engine.block([spamKey])
        #expect(try await h.subjects() == before)
        let undo = try await h.engine.block([spamDomain], cleaning: true)
        #expect(!undo.isEmpty)
        #expect(try await h.subjects() == before.filter { !$0.hasPrefix("Old") })
        try await h.settle()
        #expect(try await h.isOnServer("Old 1", in: .trash))
        #expect(try await h.isOnServer("Old 2", in: .trash))

        try await h.engine.undo(undo)
        #expect(try await h.policy().rules.map(\.key) == [spamKey])
        #expect(try await h.subjects() == before)
        try await h.settle()
        #expect(try await h.isOnServer("Old 1", in: .inbox))
        #expect(try await h.isOnServer("Old 2", in: .inbox))
        try await h.expectConverged()
    }

    @Test(arguments: modes) func offlineItWaitsInTheQueue(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.backend.deliver(from: spammer, subject: "Here", date: Date())
        try await h.engine.refresh()
        await h.backend.setPersistentFailure(.offline)
        let undo = try await h.engine.block([spamKey], cleaning: true)
        #expect(try await !h.subjects().contains("Here"))
        #expect(try await !h.isOnServer("Here", in: .trash))
        try await h.engine.undo(undo)
        #expect(try await h.subjects().contains("Here"))
        #expect(try await h.policy().rules.isEmpty)
        try await h.engine.block([spamKey], cleaning: true)
        await h.backend.clearFailures()
        await h.engine.networkBecameAvailable()
        try await h.settle()
        #expect(try await h.isOnServer("Here", in: .trash))
        try await h.expectConverged()
    }

    /// What somebody moves back is not thrown away again, whether from this Mac or from another device.
    @Test(arguments: modes) func eachMessageIsMovedOnce(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.engine.block([spamKey])
        try await h.backend.deliver(from: spammer, subject: "Wanted", date: Date())
        try await h.engine.refresh()
        try await h.settle()
        let inbox = try #require(await h.backend.mailboxID(for: .inbox))
        try await h.backend.remoteMove(h.remote("Wanted"), to: inbox)
        try await h.engine.refresh()
        try await h.settle()
        #expect(try await h.subjects().contains("Wanted"))
        #expect(try await h.isOnServer("Wanted", in: .inbox))
    }

    @Test(arguments: modes) func unblocking(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.engine.block([spamKey])
        try await h.engine.unblock([spamKey])
        #expect(try await h.policy().rules.isEmpty)
        try await h.backend.deliver(from: spammer, subject: "Back", date: Date())
        try await h.engine.refresh()
        #expect(try await h.subjects().contains("Back"))
        // With the Screener on, they must not have to be let in once more.
        try await h.store.setScreening(true, account: h.account)
        try await h.engine.block([spamKey])
        try await h.engine.unblock([spamKey])
        #expect(try await h.policy().rule(spamKey)?.decision == .allowed)
    }

    /// Mail from before the decision that is only now loaded: older pages, the first load of the mailbox.
    @Test(arguments: modes) func oldMailIsLeftAlone(_ mode: ContainerKind) async throws {
        let old = FakeMessage(key: 901, from: spammer, to: [owner], subject: "Old", text: "", date: Date(timeIntervalSince1970: 1_700_050_000))
        let h = try await Harness(mode, data: dataset(extra: [old]))
        try await h.engine.block([spamKey])
        try await h.engine.refresh()
        #expect(try await h.subjects().contains("Old"))
    }

    @Test(arguments: modes) func rulesOfAnotherAccountDoNotCount(_ mode: ContainerKind) async throws {
        let first = try await harness(mode)
        let data = FakeDataset(owner: bob, userMailboxes: [], messages: [
            FakeMessage(key: 1, from: ann, to: [bob], subject: "Hello", text: "", date: Date(timeIntervalSince1970: 1_700_000_000))])
        let second = try await Harness(mode, data: data, store: first.store, email: bob.email)
        try await second.engine.refresh()
        try await first.engine.block([spamKey])
        try await second.backend.deliver(from: spammer, subject: "For Bob", date: Date())
        try await second.engine.refresh()
        #expect(try await second.subjects().contains("For Bob"))
        #expect(try await second.policy().rules.isEmpty)
    }
}

@Suite struct MutingTests {
    @Test(arguments: modes) func newMessagesAreArchivedQuietly(_ mode: ContainerKind) async throws {
        let h = try await harness(mode), new = Announcements(h.engine)
        let undo = try await h.engine.mute([h.row("Message 5").id])
        #expect(try await !h.subjects().contains("Message 5"))
        #expect(try await h.muted().count == 1)
        #expect(!undo.isEmpty)
        try await h.settle()
        try await h.reply("Re: Message 5", to: "Message 5")
        try await h.reply("Re: Message 4", to: "Message 4")
        try await h.engine.refresh()
        #expect(try await !h.subjects().contains("Re: Message 5"))
        #expect(try await h.subjects().contains("Re: Message 4"))
        #expect(try await new.subjects(h) == [["Re: Message 4"]])
        try await h.settle()
        #expect(try await !h.isOnServer("Re: Message 5", in: .inbox))
        // Not marked read: nobody has read it.
        #expect(try await !h.remoteHeader("Re: Message 5").isRead)
        let archived = try await h.store.messages(in: h.archive().id, limit: 100).fetch().first { $0.subject == "Re: Message 5" }
        #expect(try await h.muted().contains(#require(archived?.threadID)))
        try await h.expectConverged()
    }

    @Test(arguments: modes) func aMessageToTheOwnerAloneUnmutes(_ mode: ContainerKind) async throws {
        let h = try await harness(mode), new = Announcements(h.engine)
        try await h.engine.mute([h.row("Message 5").id])
        try await h.settle()
        try await h.reply("To me", to: "Message 5", recipients: [owner])
        try await h.engine.refresh()
        #expect(try await h.subjects().contains("To me"))
        #expect(try await h.muted().isEmpty)
        try await h.reply("To all", to: "Message 5")
        try await h.engine.refresh()
        #expect(try await h.subjects().contains("To all"))
        #expect(try await Set(new.subjects(h).joined()) == ["To me", "To all"])
    }

    @Test(arguments: modes) func undoAndUnmute(_ mode: ContainerKind) async throws {
        let h = try await harness(mode), before = try await h.subjects(), id = try await h.row("Message 5").id
        try await h.engine.undo(try await h.engine.mute([id]))
        #expect(try await h.subjects() == before)
        #expect(try await h.muted().isEmpty)
        try await h.engine.mute([id])
        try await h.engine.unmute([id])
        #expect(try await h.muted().isEmpty)
        #expect(try await !h.subjects().contains("Message 5"))
        try await h.settle()
        try await h.reply("Re: Message 5", to: "Message 5")
        try await h.engine.refresh()
        #expect(try await h.subjects().contains("Re: Message 5"))
        try await h.settle()
        try await h.expectConverged()
    }

    @Test(arguments: modes) func offline(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        await h.backend.setPersistentFailure(.offline)
        try await h.engine.mute([h.row("Message 5").id])
        #expect(try await !h.subjects().contains("Message 5"))
        #expect(try await h.isOnServer("Message 5", in: .inbox))
        await h.backend.clearFailures()
        await h.engine.networkBecameAvailable()
        try await h.settle()
        #expect(try await !h.isOnServer("Message 5", in: .inbox))
        try await h.expectConverged()
    }
}

@Suite struct ScreenerTests {
    @Test(arguments: modes) func newSendersWait(_ mode: ContainerKind) async throws {
        let h = try await harness(mode), new = Announcements(h.engine), before = try await h.subjects(), unread = try await h.unread()
        try await h.store.setScreening(true, account: h.account)
        #expect(try await h.subjects() == before)
        #expect(try await h.screened().isEmpty)
        try await h.backend.deliver(from: bob, subject: "First", date: Date())
        try await h.backend.deliver(from: bob, subject: "Second", date: Date().addingTimeInterval(1))
        try await h.backend.deliver(from: spammer, subject: "Offer", date: Date().addingTimeInterval(2))
        try await h.engine.refresh()
        #expect(try await h.subjects() == before)
        #expect(try await h.unread() == unread)
        #expect(try await h.store.inboxUnreadCounts().fetch()[h.account] == unread)
        let waiting = try await h.screened()
        #expect(waiting.map(\.id) == [spammer.email, bob.email])
        #expect(waiting.last?.latest.subject == "Second")
        #expect(waiting.last?.messages.count == 2)
        #expect(waiting.last?.unreadCount == 2)
        // Nothing has moved on the server.
        #expect(try await h.isOnServer("First", in: .inbox))
        #expect(try await h.store.pendingActions(of: h.account).fetch().isEmpty)

        try await h.engine.allow([SenderKey(address: bob.email)!])
        #expect(try await Array(h.subjects().prefix(2)) == ["Second", "First"])
        try await h.engine.block([spamKey], cleaning: true)
        #expect(try await h.screened().isEmpty)
        #expect(try await !h.subjects().contains("Offer"))
        try await h.settle()
        #expect(try await h.isOnServer("Offer", in: .trash))
        #expect(try await new.subjects(h).isEmpty)
        try await h.expectConverged()
    }

    /// The mail came by an event, without a full pass: the server's counter is reread at once and not after the usual interval.
    @Test(arguments: modes) func theCounterKeepsUp(_ mode: ContainerKind) async throws {
        let h = try await Harness(mode, configure: { $0.mailboxRefreshInterval = .seconds(3600) })
        try await h.engine.refresh()
        try await h.engine.start()
        let unread = try await h.unread()
        #expect(unread > 0)
        try await h.store.setScreening(true, account: h.account)
        try await h.backend.deliver(from: bob, subject: "First", date: Date())
        try await eventually { try await h.screened().count == 1 }
        try await eventually { try await h.unread() == unread }
        await h.engine.stop()
    }

    /// Actions on the whole list do not touch what waits.
    @Test(arguments: modes) func bulkActionsLeaveItAlone(_ mode: ContainerKind) async throws {
        let h = try await harness(mode), inbox = try await h.mailbox(.inbox).id
        let keys = try await h.store.conversationKeys(in: inbox).fetch(), unread = try await h.store.unreadMessageIDs(in: inbox).fetch()
        try await h.store.setScreening(true, account: h.account)
        // One starts a conversation, the other is in one that is on the screen.
        try await h.backend.deliver(from: bob, subject: "First", date: Date())
        try await h.backend.deliver(from: bob, subject: "Re: Message 5", date: Date(), replyingTo: h.remote("Message 5"), recipients: [owner])
        try await h.engine.refresh()
        #expect(try await h.screened().first?.messages.count == 2)
        #expect(try await h.store.conversationKeys(in: inbox).fetch() == keys)
        #expect(try await h.store.unreadMessageIDs(in: inbox).fetch() == unread)
        let found = try await h.store.messages(ofConversations: keys, in: inbox).fetch()
        #expect(try await h.store.rows(found.map(\.id)).fetch().allSatisfy { $0.from.first?.email != bob.email })
        try await h.store.setScreening(false, account: h.account)
        #expect(try await h.store.unreadMessageIDs(in: inbox).fetch().count == unread.count + 2)
    }

    @Test(arguments: modes) func turningItOffShowsEverything(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.store.setScreening(true, account: h.account)
        try await h.backend.deliver(from: bob, subject: "First", date: Date())
        try await h.engine.refresh()
        #expect(try await !h.subjects().contains("First"))
        try await h.store.setScreening(false, account: h.account)
        #expect(try await h.subjects().contains("First"))
        #expect(try await h.screened().isEmpty)
        try await h.expectConverged()
        // Once more: by now they have written before.
        try await h.store.setScreening(true, account: h.account)
        #expect(try await h.subjects().contains("First"))
    }

    @Test(arguments: modes) func knownSendersPass(_ mode: ContainerKind) async throws {
        let h = try await harness(mode)
        try await h.store.setScreening(true, account: h.account)
        try await h.backend.deliver(from: ann, subject: "Has written before", date: Date())
        try await h.backend.deliver(from: bob, subject: "VIP", date: Date())
        try await h.engine.refresh()
        #expect(try await h.subjects().contains("Has written before"))
        #expect(try await !h.subjects().contains("VIP"))
        try await h.store.setVIP(bob.email, true, account: h.account)
        #expect(try await h.subjects().contains("VIP"))
        #expect(try await h.screened().isEmpty)
    }

    /// The list on the screen follows a decision without anything else changing.
    @Test(arguments: modes) func theListFollowsDecisions(_ mode: ContainerKind) async throws {
        let h = try await harness(mode), inbox = try await h.mailbox(.inbox).id, store = h.store
        try await h.store.setScreening(true, account: h.account)
        try await h.backend.deliver(from: bob, subject: "First", date: Date())
        try await h.engine.refresh()
        let appeared = Task {
            for try await rows in store.messages(in: inbox, limit: 100).values where rows.contains(where: { $0.subject == "First" }) { return true }
            return false
        }
        try await h.engine.allow([SenderKey(domainOf: bob.email)!])
        #expect(try await appeared.value)
    }
}

@Suite struct ServerFilterTests {
    private func make(_ filters: FakeFilterBackend) async throws -> (Harness, FilterEngine) {
        let h = try await harness(.labels)
        return (h, FilterEngine(store: h.store, account: h.account, backend: filters, retryInterval: .milliseconds(20)))
    }

    @Test func filtersFollowTheBlockedAddresses() async throws {
        let filters = FakeFilterBackend(), (h, engine) = try await make(filters)
        await engine.start()
        try await h.engine.block([spamKey, spamDomain])
        try await eventually { await filters.filters() == [.init(sender: spamKey, place: .trash)] }
        try await eventually { try await h.policy().rule(spamKey)?.isOnServer == true }
        #expect(try await h.policy().rule(spamDomain)?.isOnServer == false)
        try await h.store.setBlockedPlace(.junk, account: h.account)
        try await eventually { await filters.filters() == [.init(sender: spamKey, place: .junk)] }
        try await h.store.setBlocksOnServer(false, account: h.account)
        try await eventually { await filters.filters().isEmpty }
        try await h.store.setBlocksOnServer(true, account: h.account)
        try await eventually { await filters.filters().count == 1 }
        try await h.engine.unblock([spamKey])
        try await eventually { await filters.filters().isEmpty }
        await engine.stop()
    }

    @Test func failures() async throws {
        let filters = FakeFilterBackend(), (h, engine) = try await make(filters)
        await filters.setFailure(BackendError.offline)
        try await h.engine.block([spamKey])
        await engine.sync()
        #expect(engine.status.problem == .offline)
        await filters.setFailure(nil)
        try await eventually { await filters.filters().count == 1 && engine.status.problem == nil }

        await filters.setFailure(FilterError.accessNotGranted)
        try await h.engine.undo(try await h.engine.block([SenderKey(address: other.email)!]))
        try await h.engine.block([SenderKey(address: other.email)!])
        await engine.sync()
        #expect(engine.status.problem == .accessNeeded)
        // The policy of this Mac does not depend on it.
        try await h.backend.deliver(from: other, subject: "Buy", date: Date())
        try await h.engine.refresh()
        #expect(try await !h.subjects().contains("Buy"))
        await engine.stop()
    }
}
