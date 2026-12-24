import Foundation
import Synchronization
import Testing
import ZestCore
import ZestMime
@testable import ZestStore
@testable import ZestEngine

private let bob = EmailAddress(name: "Bob", email: "bob@example.com")
private let hour: TimeInterval = 3600, day: TimeInterval = 86400

/// The engine's time: real time plus what the test has added.
private final class TestClock: Sendable {
    private let offset = Mutex<TimeInterval>(0)
    var now: Date { Date().addingTimeInterval(offset.withLock { $0 }) }
    func advance(_ seconds: TimeInterval) { offset.withLock { $0 += seconds } }
}

private struct Bench {
    let h: Harness, clock: TestClock

    init(_ mode: ContainerKind, clock: TestClock = TestClock(), store: Store? = nil, backend: FakeBackend? = nil, starts: Bool = true) async throws {
        self.clock = clock
        h = try await Harness(mode, store: store, backend: backend, configure: {
            $0.now = { clock.now }
            $0.undoSendDelay = .zero
            $0.eagerRoles = [.inbox, .sent]
        })
        guard starts else { return }
        try await h.engine.refresh()
        try await h.engine.start()
    }

    /// The same mailbox after the app has been launched again.
    func relaunched(starts: Bool = true) async throws -> Bench {
        await h.engine.stop()
        return try await Bench(h.mode, clock: clock, store: h.store, backend: h.backend, starts: starts)
    }

    func schedule() async throws -> [ScheduledItem] { try await h.store.schedule(of: h.account).fetch() }
    func returned() async throws -> [ReturnedConversation] { try await h.store.returned(of: h.account).fetch() }
    func snoozed() async throws -> [MessageRow] {
        guard let mailbox = AppMailbox.snoozed(in: try await h.store.mailboxes(of: h.account).fetch()) else { return [] }
        try await h.engine.open(mailbox.id)
        return try await h.store.messages(in: mailbox.id, limit: 100).fetch()
    }
    /// Time passes and the app notices, as after sleep.
    func pass(_ seconds: TimeInterval) async throws {
        clock.advance(seconds)
        try await h.engine.checkSchedule()
        try await h.engine.refresh()
        try await h.engine.checkSchedule()
        try await h.engine.sendPendingActions()
    }
    func newDraft(_ subject: String, reminder: ReplyReminder? = nil) async throws -> DraftID {
        let id = try await h.engine.createDraft()
        var content = DraftContent(to: [bob], subject: subject, html: "<p>Hello</p>")
        content.reminder = reminder
        try await h.engine.saveDraft(id, content)
        return id
    }
    func onServer(_ role: MailboxRole, _ subject: String) async throws -> [RemoteHeader] {
        let id = try #require(await h.backend.mailboxID(for: role))
        return await h.backend.headers(in: id).filter { $0.subject == subject }
    }
}

@Suite struct SnoozeTests {
    @Test(arguments: modes) func leavesInboxAndReturns(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 2")
        let news = b.h.engine.returnedMail()
        try await b.h.engine.snooze([row.id], until: b.clock.now + hour)
        #expect(try await !b.h.subjects().contains("Message 2"))
        #expect(try await b.snoozed().map(\.id) == [row.id])
        try await b.h.engine.sendPendingActions()
        #expect(try await !b.h.isOnServer("Message 2", in: .inbox))

        try await b.pass(hour / 2)
        #expect(try await b.returned().isEmpty)
        try await b.pass(hour / 2 + 1)
        #expect(try await b.h.isOnServer("Message 2", in: .inbox))
        let back = try #require(try await b.returned().first)
        #expect(back.rows.map(\.id) == [row.id] && back.item.reason == .due && !back.item.isSeen)
        #expect(try await b.snoozed().isEmpty)
        var iterator = news.makeAsyncIterator()
        #expect(await iterator.next() == [ReturnedMail(message: row.id, reason: .due)])
        try await b.h.expectConverged()
        // It is not new mail, and the mark goes with the archiving after a day.
        try await b.h.engine.markReturnedSeen([row.id])
        #expect(try await b.returned().first?.item.isSeen == true)
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func timerFiresByItself(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 3")
        try await b.h.engine.snooze([row.id], until: b.clock.now + 0.3)
        #expect(try await !b.h.subjects().contains("Message 3"))
        try await eventually { try await b.returned().map(\.item.message) == [row.id] }
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func undoPutsEverythingBack(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 1"), before = try await b.h.subjects()
        let undo = try await b.h.engine.snooze([row.id], until: b.clock.now + hour)
        try await b.h.engine.sendPendingActions()
        // Snoozed once more for another time, and that is undone too.
        let again = try await b.h.engine.snooze([row.id], until: b.clock.now + 5 * hour)
        #expect(!again.isEmpty)
        #expect(try await b.schedule().count == 1)
        try await b.h.engine.undo(again)
        #expect(abs(try #require(try await b.schedule().first).due.timeIntervalSince(b.clock.now + hour)) < 60)
        try await b.h.engine.undo(undo)
        #expect(try await b.h.subjects() == before)
        #expect(try await b.schedule().isEmpty)
        try await b.pass(2 * hour)
        #expect(try await b.returned().isEmpty)
        try await b.h.expectConverged()
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func unsnoozeByHand(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 1")
        try await b.h.engine.snooze([row.id], until: b.clock.now + hour)
        let undo = try await b.h.engine.unsnooze([row.id])
        #expect(try await b.h.subjects().contains("Message 1"))
        #expect(try await b.schedule().isEmpty)
        try await b.h.engine.undo(undo)
        #expect(try await b.snoozed().map(\.id) == [row.id])
        #expect(try await b.schedule().count == 1)
        try await b.pass(2 * hour)
        #expect(try await b.h.subjects().contains("Message 1"))
        try await b.h.expectConverged()
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func replyWakesEarly(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 4")
        try await b.h.engine.snooze([row.id], until: b.clock.now + day)
        try await b.h.engine.sendPendingActions()
        let rfc = try await b.h.remote("Message 4")
        try await b.h.backend.deliver(from: ann, subject: "Re: Message 4", replyingTo: rfc)
        try await eventually { try await b.returned().first?.item.reason == .reply }
        #expect(try await b.h.subjects().contains("Message 4"))
        #expect(Set(try #require(try await b.returned().first).rows.map(\.subject)) == ["Message 4", "Re: Message 4"])
        await b.h.engine.stop()
    }

    /// A reply that waits in the Screener is not in Inbox for the user: it wakes the conversation when its sender is let in.
    @Test(arguments: modes) func aHeldReplyDoesNotWake(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 4")
        try await b.h.store.setScreening(true, account: b.h.account)
        try await b.h.engine.snooze([row.id], until: b.clock.now + day)
        try await b.h.engine.sendPendingActions()
        try await b.h.backend.deliver(from: bob, subject: "Re: Message 4", date: Date(), replyingTo: b.h.remote("Message 4"))
        try await eventually { try await b.h.store.screenedSenders(of: b.h.account).fetch().count == 1 }
        try await b.h.engine.checkSchedule()
        #expect(try await b.returned().isEmpty)
        #expect(try await b.schedule().count == 1)
        try await b.h.engine.allow([SenderKey(address: bob.email)!])
        try await eventually { try await b.returned().first?.item.reason == .reply }
        #expect(try await b.h.subjects().contains("Message 4"))
        await b.h.engine.stop()
    }

    /// Muting deals with a conversation that is back, as archiving does.
    @Test(arguments: modes) func mutingAReturnedOne(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 2")
        try await b.h.engine.snooze([row.id], until: b.clock.now + hour)
        try await b.pass(2 * hour)
        #expect(try await b.returned().count == 1)
        let undo = try await b.h.engine.mute([row.id])
        #expect(try await b.returned().isEmpty)
        #expect(try await b.schedule().isEmpty)
        #expect(try await !b.h.subjects().contains("Message 2"))
        try await b.h.engine.undo(undo)
        #expect(try await b.returned().map(\.item.message) == [row.id])
        #expect(try await b.h.subjects().contains("Message 2"))
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func overdueReturnsAtLaunchWithoutNetwork(_ mode: ContainerKind) async throws {
        var b = try await Bench(mode)
        let row = try await b.h.row("Message 5")
        try await b.h.engine.snooze([row.id], until: b.clock.now + hour)
        try await b.h.engine.sendPendingActions()
        b = try await b.relaunched(starts: false)
        b.clock.advance(3 * day)
        await b.h.backend.setPersistentFailure(.offline)
        try await b.h.engine.start()
        try await eventually { try await b.returned().map(\.item.message) == [row.id] }
        #expect(try await b.h.subjects().contains("Message 5"))
        await b.h.backend.clearFailures()
        await b.h.engine.networkBecameAvailable()
        try await eventually { try await b.h.isOnServer("Message 5", in: .inbox) }
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func handledElsewhereIsForgotten(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 2")
        try await b.h.engine.snooze([row.id], until: b.clock.now + hour)
        try await b.h.engine.sendPendingActions()
        _ = try await b.h.engine.perform(.trash([row.id]))
        try await b.pass(2 * hour)
        #expect(try await b.schedule().isEmpty)
        #expect(try await !b.h.subjects().contains("Message 2"))
        await #expect(throws: EngineError.nothingToSnooze) { try await b.h.engine.snooze([row.id], until: b.clock.now + hour) }
        await #expect(throws: EngineError.timeIsPast) { try await b.h.engine.snooze([row.id], until: b.clock.now - 1) }
        await b.h.engine.stop()
    }

    /// The local copy was rebuilt and the messages have other ids: the Message-ID still finds them.
    @Test(arguments: modes) func survivesNewServerIDs(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 2")
        try await b.h.engine.snooze([row.id], until: b.clock.now + hour)
        try await b.h.engine.sendPendingActions()
        #expect(try await b.snoozed().count == 1)
        if mode == .folders {
            let folder = try #require(await b.h.backend.mailboxID(forPath: "ZestMail/Snoozed"))
            _ = try await b.h.backend.renumberMailbox(folder)
        } else {
            await b.h.backend.expireHistory()
        }
        try await b.h.engine.refresh()
        try await b.pass(2 * hour)
        #expect(try await b.returned().first?.rows.first?.subject == "Message 2")
        try await b.h.expectConverged()
        await b.h.engine.stop()
    }

    /// Two accounts in one database: an engine does not touch the other's conversations.
    @Test(arguments: modes) func onlyOwnAccount(_ mode: ContainerKind) async throws {
        let store = try Store.inMemory(), clock = TestClock()
        let first = try await Bench(mode, clock: clock, store: store)
        let other = try await Harness(mode, store: store, email: "other@example.com", configure: { $0.now = { clock.now } })
        try await other.engine.refresh()
        let row = try await first.h.row("Message 2")
        await #expect(throws: EngineError.nothingToSnooze) { try await other.engine.snooze([row.id], until: clock.now + hour) }
        try await first.h.engine.snooze([row.id], until: clock.now + hour)
        clock.advance(2 * hour)
        try await other.engine.checkSchedule()
        #expect(try await first.returned().isEmpty)
        await first.h.engine.stop()
    }
}

@Suite struct ReminderTests {
    @Test(arguments: modes) func comesBackWithoutReply(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode)
        try await b.h.engine.send(b.newDraft("Question", reminder: .days(3)))
        try await eventually { try await b.h.subjects(.sent).contains("Question") }
        try await b.pass(day)
        #expect(try await b.schedule().map(\.subject) == ["Question"])
        #expect(try await b.returned().isEmpty)
        try await b.pass(2 * day + hour)
        let back = try #require(try await b.returned().first)
        #expect(back.item.reason == .noReply && back.rows.map(\.subject) == ["Question"])
        // Nothing has moved on the server.
        #expect(try await b.onServer(.sent, "Question").count == 1)
        // Written off together with the conversation, and back with Undo.
        let trashed = try await b.h.engine.perform(.trash([back.rows[0].id]))
        #expect(try await b.schedule().isEmpty)
        try await b.h.engine.undo(trashed)
        #expect(try await b.returned().count == 1)
        let undo = try await b.h.engine.dismissReturned([back.rows[0].id])
        #expect(try await b.returned().isEmpty)
        try await b.h.engine.undo(undo)
        #expect(try await b.returned().count == 1)
        await b.h.engine.stop()
    }

    /// Archived together with ordinary mail: one step to undo.
    @Test(arguments: modes) func undoOfAMixedArchive(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode)
        try await b.h.engine.send(b.newDraft("Question", reminder: .days(1)))
        try await eventually { try await b.h.subjects(.sent).contains("Question") }
        try await b.pass(day + hour)
        let back = try #require(try await b.returned().first).rows.map(\.id), before = try await b.h.subjects()
        let undo = try await b.h.engine.perform(.archive([b.h.row("Message 2").id])) + b.h.engine.dismissReturned(back)
        #expect(try await b.returned().isEmpty)
        #expect(try await b.h.subjects() == before.filter { $0 != "Message 2" })
        try await b.h.engine.undo(undo)
        #expect(try await b.returned().first?.rows.map(\.id) == back)
        #expect(try await b.h.subjects() == before)
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func replyCancels(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode)
        try await b.h.engine.send(b.newDraft("Question", reminder: .days(1)))
        try await eventually { try await b.h.subjects(.sent).contains("Question") }
        let rfc = try #require(try await b.onServer(.sent, "Question").first?.id)
        try await b.h.backend.deliver(from: bob, subject: "Re: Question", replyingTo: rfc)
        try await eventually { try await b.schedule().isEmpty }
        try await b.pass(2 * day)
        #expect(try await b.returned().isEmpty)
        await b.h.engine.stop()
    }

    /// The reply came while the app was not running: the reminder has to look before it speaks.
    @Test(arguments: modes) func replyWhileAwayCancels(_ mode: ContainerKind) async throws {
        var b = try await Bench(mode)
        try await b.h.engine.send(b.newDraft("Question", reminder: .days(1)))
        try await eventually { try await b.h.subjects(.sent).contains("Question") }
        let rfc = try #require(try await b.onServer(.sent, "Question").first?.id)
        b = try await b.relaunched(starts: false)
        let news = b.h.engine.returnedMail()
        b.clock.advance(2 * day)
        try await b.h.backend.deliver(from: bob, subject: "Re: Question", replyingTo: rfc)
        try await b.h.engine.start()
        try await eventually { try await b.schedule().isEmpty }
        #expect(try await b.returned().isEmpty)
        _ = news
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func onSentMessage(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode)
        try await b.h.engine.send(b.newDraft("Plain"))
        try await eventually { try await b.h.subjects(.sent).contains("Plain") }
        let sent = try await b.h.row("Plain", in: .sent).id, received = try await b.h.row("Message 1").id
        await #expect(throws: EngineError.alreadyReplied) { try await b.h.engine.remind([received], at: b.clock.now + day) }
        try await b.h.engine.remind([sent, received], at: b.clock.now + day)
        try await b.h.engine.remind([sent], at: b.clock.now + 2 * day)
        let item = try #require(try await b.schedule().first)
        #expect(try await b.schedule().count == 1)
        #expect(item.people == [bob])
        try await b.h.engine.cancelReminder(item.id)
        #expect(try await b.schedule().isEmpty)
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func takenBackWithTheMessage(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), id = try await b.newDraft("Question", reminder: .days(1))
        try await b.h.engine.send(id, undoDelay: .seconds(60))
        #expect(try await b.schedule().count == 1)
        #expect(try await b.h.engine.undoSend(id))
        #expect(try await b.schedule().isEmpty)
        #expect(try await b.h.store.draft(id).fetch()?.content.reminder == .days(1))
        await b.h.engine.stop()
    }
}

@Suite struct SendLaterTests {
    @Test(arguments: modes) func waitsAsDraftAndGoesOut(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), id = try await b.newDraft("Later", reminder: .days(1))
        try await b.h.engine.schedule(id, at: b.clock.now + hour)
        try await eventually { try await b.onServer(.drafts, "Later").count == 1 }
        // Quitting sends only what is in the undo time.
        try await b.h.engine.flushDrafts()
        #expect(try await b.onServer(.sent, "Later").isEmpty)
        #expect(try await b.schedule().map(\.draft) == [id])
        try await b.pass(hour + 1)
        try await eventually {
            guard try await b.onServer(.sent, "Later").count == 1, try await b.onServer(.drafts, "Later").isEmpty else { return false }
            return try await b.h.store.drafts(of: b.h.account).fetch().isEmpty
        }
        // Now the reminder is what waits.
        #expect(try await b.schedule().map(\.kind) == [.reminder])
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func survivesRelaunchAndAsksWhenLate(_ mode: ContainerKind) async throws {
        var b = try await Bench(mode)
        let soon = try await b.newDraft("Slightly late"), late = try await b.newDraft("Very late")
        try await b.h.engine.schedule(soon, at: b.clock.now + 10 * hour)
        try await b.h.engine.schedule(late, at: b.clock.now + hour)
        try await eventually { try await b.onServer(.drafts, "Very late").count == 1 }
        b = try await b.relaunched(starts: false)
        b.clock.advance(10 * hour + 600)
        try await b.h.engine.start()
        try await eventually { try await b.onServer(.sent, "Slightly late").count == 1 }
        #expect(try await b.schedule().first { $0.draft == late }?.state == .late)
        #expect(try await b.onServer(.sent, "Very late").isEmpty)
        // The user says "send now".
        try await b.h.engine.send(late, undoDelay: .zero)
        try await eventually { try await b.onServer(.sent, "Very late").count == 1 }
        #expect(try await b.schedule().isEmpty)
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func noLimitMeansNoQuestion(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), id = try await b.newDraft("Whenever")
        await b.h.engine.setLateSendLimit(nil)
        try await b.h.engine.schedule(id, at: b.clock.now + hour)
        try await b.pass(5 * day)
        try await eventually { try await b.onServer(.sent, "Whenever").count == 1 }
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func editingAndRescheduling(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), id = try await b.newDraft("Later")
        try await b.h.engine.schedule(id, at: b.clock.now + hour)
        try await b.h.engine.schedule(id, at: b.clock.now + 3 * hour)
        try await b.pass(2 * hour)
        #expect(try await b.schedule().first?.state == .waiting)
        #expect(try await b.onServer(.sent, "Later").isEmpty)
        try await b.h.engine.openDraft(id)
        #expect(try await b.schedule().isEmpty)
        #expect(try await b.h.store.draft(id).fetch()?.isOpen == true)
        try await b.pass(2 * hour)
        #expect(try await b.onServer(.sent, "Later").isEmpty)
        try await b.h.engine.schedule(id, at: b.clock.now + hour)
        try await b.h.engine.discardDraft(id)
        #expect(try await b.schedule().isEmpty)
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func archivesNowAndRestores(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), row = try await b.h.row("Message 3")
        let id = try await b.h.engine.createDraft(.reply, to: row.id)
        try await b.h.engine.schedule(id, at: b.clock.now + hour, archiving: true)
        #expect(try await !b.h.subjects().contains("Message 3"))
        try await b.h.engine.openDraft(id)
        #expect(try await b.h.subjects().contains("Message 3"))
        try await b.h.engine.schedule(id, at: b.clock.now + hour, archiving: true)
        try await b.pass(hour + 1)
        try await eventually { try await b.onServer(.sent, "Re: Message 3").count == 1 }
        #expect(try await !b.h.subjects().contains("Message 3"))
        await b.h.engine.stop()
    }

    @Test(arguments: modes) func refusals(_ mode: ContainerKind) async throws {
        let b = try await Bench(mode), empty = try await b.h.engine.createDraft(), id = try await b.newDraft("Later")
        await #expect(throws: EngineError.noRecipients) { try await b.h.engine.schedule(empty, at: b.clock.now + hour) }
        await #expect(throws: EngineError.timeIsPast) { try await b.h.engine.schedule(id, at: b.clock.now - 1) }
        // The address was removed while the message was waiting: it is held, not lost.
        var content = try #require(try await b.h.store.draft(id).fetch()).content
        try await b.h.engine.schedule(id, at: b.clock.now + hour)
        content.from = "gone@example.com"
        try await b.h.store.updateDraft(id, content)
        try await b.pass(hour + 1)
        let item = try #require(try await b.schedule().first)
        #expect(item.state == .late && item.problem?.contains("gone@example.com") == true)
        await b.h.engine.stop()
    }
}
