import Foundation
import Testing
import ZestCore
@testable import ZestImap

/// Every way of synchronizing gives the same result.
private let servers = [FakeImapServer.everything, FakeImapServer.condStore, FakeImapServer.plain]

@Suite struct SyncTests {
    @Test(arguments: servers) func firstCursorBringsNothing(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let batch = try await mailbox.backend.changes(in: .mailbox(.init("INBOX")), since: nil, limit: 10)
        #expect(batch.upserts.isEmpty && batch.removals.isEmpty && !batch.hasMore && !batch.resetRequired)
        let quiet = try await mailbox.changes(since: batch.nextCursor)
        #expect(quiet.upserts.isEmpty && quiet.removals.isEmpty && !quiet.resetRequired)
    }

    @Test(arguments: servers) func newMailFlagsAndDeletions(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let cursor = try await mailbox.cursor()
        let new = mailbox.imap.add(mail("New", extra: "References: <a@x> <b@x>\nIn-Reply-To: <b@x>\n"), to: "INBOX")
        mailbox.imap.setFlags(["\\Seen", "\\Flagged", "\\Answered"], 1, in: "INBOX")
        mailbox.imap.expunge(2, in: "INBOX")

        let batch = try await mailbox.changes(since: cursor)
        #expect(Set(batch.upserts.map(\.subject)) == ["New", "Message 1"])
        #expect(batch.removals == [mailbox.id(2)])
        let header = try #require(batch.upserts.first { $0.id == mailbox.id(new) })
        #expect(header.mailboxes == [RemoteMailboxID("INBOX")] && header.rfcMessageID == "New@example.com")
        #expect(header.inReplyTo == "b@x" && header.references == ["a@x", "b@x"] && !header.isRead && header.threadID == nil)
        let changed = try #require(batch.upserts.first { $0.id == mailbox.id(1) })
        #expect(changed.isRead && changed.isFlagged && changed.isAnswered)

        // Applied once, it does not come again
        let next = try await mailbox.changes(since: batch.nextCursor)
        #expect(next.upserts.isEmpty && next.removals.isEmpty)
        // And from the old cursor it does
        #expect(try await mailbox.changes(since: cursor).removals == [mailbox.id(2)])
    }

    @Test(arguments: servers) func unmarkingIsNoticed(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let cursor = try await mailbox.cursor()
        mailbox.imap.setFlags([], 2, in: "INBOX")
        let batch = try await mailbox.changes(since: cursor)
        #expect(batch.upserts.map(\.id) == [mailbox.id(2)] && batch.upserts[0].isRead == false)
    }

    /// Marked deleted but not expunged: another client may leave messages like this for years.
    @Test(arguments: servers) func markedDeletedIsGone(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let cursor = try await mailbox.cursor()
        mailbox.imap.setFlags(["\\Deleted"], 3, in: "INBOX")
        let batch = try await mailbox.changes(since: cursor)
        #expect(batch.upserts.isEmpty && batch.removals == [mailbox.id(3)])
        #expect(try await mailbox.backend.page(of: .init("INBOX"), before: nil, limit: 10).headers.map(\.subject) == ["Message 2", "Message 1"])
        // Changed their mind
        mailbox.imap.setFlags([], 3, in: "INBOX")
        #expect(try await mailbox.changes(since: batch.nextCursor).upserts.map(\.subject) == ["Message 3"])
    }

    @Test(arguments: servers) func rebuiltFolderNeedsReset(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let cursor = try await mailbox.cursor()
        mailbox.imap.resetValidity("INBOX")
        let batch = try await mailbox.changes(since: cursor)
        #expect(batch.resetRequired && batch.nextCursor == cursor)
        // Old ids mean nothing, although the numbers may exist
        #expect(try await mailbox.backend.fetchHeaders([ImapMessageKey(folder: "INBOX", validity: 1000, uid: 1).id]).isEmpty)
        #expect(try await mailbox.changes(since: try await mailbox.cursor()).upserts.isEmpty)
    }

    @Test(arguments: servers) func largeChangesComeInParts(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        var cursor = try await mailbox.cursor()
        for key in 1...7 { mailbox.imap.add(mail("Burst \(key)"), to: "INBOX") }
        var subjects: [String] = [], batches = 0
        while true {
            let batch = try await mailbox.changes(since: cursor, limit: 3)
            #expect(batch.upserts.count <= 3 && batch.nextCursor != cursor)
            subjects += batch.upserts.map(\.subject)
            batches += 1
            cursor = batch.nextCursor
            // Something happens between the parts
            if batches == 1 { mailbox.imap.add(mail("Late"), to: "INBOX") }
            if !batch.hasMore { break }
        }
        #expect(batches == 3 && Set(subjects) == Set((1...7).map { "Burst \($0)" }))
        #expect(try await mailbox.changes(since: cursor).upserts.map(\.subject) == ["Late"])
    }

    @Test(arguments: servers) func arrivedAndVanished(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let cursor = try await mailbox.cursor()
        for key in 1...4 { mailbox.imap.add(mail("Burst \(key)"), to: "INBOX") }
        let first = try await mailbox.changes(since: cursor, limit: 2)
        mailbox.imap.expunge(4, in: "INBOX")
        let second = try await mailbox.changes(since: first.nextCursor, limit: 2)
        #expect(second.upserts.map(\.id) == [mailbox.id(5)] && second.removals == [mailbox.id(4)])
    }

    @Test(arguments: servers) func moveIsRemovalAndArrival(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let inbox = try await mailbox.cursor(), work = try await mailbox.cursor("Work")
        try await mailbox.backend.apply(.move([mailbox.id(2)], to: .init("Work")))
        #expect(try await mailbox.changes(since: inbox).removals == [mailbox.id(2)])
        let arrived = try await mailbox.changes("Work", since: work).upserts
        #expect(arrived.map(\.rfcMessageID) == ["Message-2@example.com"] && arrived[0].id == mailbox.id(1, in: "Work"))
        #expect(arrived[0].isRead, "flags travel with the message")
    }

    @Test(arguments: servers) func connectionDropsInTheMiddle(_ capabilities: [String]) async throws {
        let mailbox = try await Mailbox(capabilities)
        let cursor = try await mailbox.cursor()
        mailbox.imap.add(mail("New"), to: "INBOX")
        mailbox.imap.plan(.dropBefore, on: "UID FETCH")
        #expect(try await mailbox.changes(since: cursor).upserts.map(\.subject) == ["New"])
        #expect(mailbox.imap.connectionCount == 2)
    }

    @Test func serverStaysSilentAfterSecondDrop() async throws {
        let mailbox = try await Mailbox()
        let cursor = try await mailbox.cursor()
        mailbox.imap.plan(.dropBefore, on: "SELECT")
        mailbox.imap.plan(.dropBefore, on: "SELECT")
        await #expect(throws: BackendError.offline) { try await mailbox.changes(since: cursor) }
        #expect(try await mailbox.changes(since: cursor).upserts.isEmpty, "the next request works again")
    }

    @Test func wrongScopesAndCursors() async throws {
        let mailbox = try await Mailbox()
        let other = try await mailbox.cursor("Work")
        for (scope, cursor) in [(SyncScope.account, nil), (.mailbox(.init("INBOX")), other), (.mailbox(.init("INBOX")), SyncCursor(rawValue: Data("x".utf8)))] {
            await #expect { _ = try await mailbox.backend.changes(in: scope, since: cursor, limit: 10) } throws: { error in
                if case BackendError.server(status: 400, _) = error { true } else { false }
            }
        }
        await #expect(throws: BackendError.notFound) { try await mailbox.cursor("Nowhere") }
    }

    /// A folder that is created only when the first message goes there.
    @Test func missingArchiveAppearsOnFirstUse() async throws {
        let mailbox = try await Mailbox { $0.removeFolder("Archive") }
        let archive = try #require(try await mailbox.backend.listMailboxes().first { $0.role == .archive })
        #expect(archive.name == "Archive" && archive.totalCount == 0 && !mailbox.imap.hasFolder("Archive"))
        #expect(try await mailbox.backend.page(of: archive.id, before: nil, limit: 10).headers.isEmpty)
        let cursor = try await mailbox.cursor("Archive")

        try await mailbox.backend.apply(.archive([mailbox.id(1)]))
        #expect(mailbox.subjects("Archive") == ["Message 1"])
        #expect(try await mailbox.changes("Archive", since: cursor).upserts.map(\.subject) == ["Message 1"])
    }

    @Test func idleReportsChangesAndSurvivesDrops() async throws {
        let mailbox = try await Mailbox()
        var events = mailbox.backend.events().makeAsyncIterator()
        try await eventually { mailbox.imap.idlers == 1 }
        mailbox.imap.add(mail("New"), to: "INBOX")
        #expect(await events.next() == .changed(.mailbox(.init("INBOX"))))

        try await eventually { mailbox.imap.idlers == 1 }
        mailbox.imap.dropConnections()
        // After reconnecting, one event for whatever was missed
        #expect(await events.next() == .changed(.mailbox(.init("INBOX"))))
        try await eventually { mailbox.imap.idlers == 1 }
        mailbox.imap.expunge(1, in: "INBOX")
        #expect(await events.next() == .changed(.mailbox(.init("INBOX"))))
    }

    @Test func idleIsRenewed() async throws {
        var timing = Mailbox.timing()
        timing.idleWindow = .milliseconds(50)
        let mailbox = try await Mailbox(timing: timing)
        let events = mailbox.backend.events()
        try await eventually { mailbox.imap.commands.filter { $0 == "IDLE" }.count >= 3 }
        #expect(mailbox.imap.connectionCount == 1)
        withExtendedLifetime(events) {}
    }

    @Test func pollingWithoutIdle() async throws {
        var timing = Mailbox.timing()
        timing.pollIntervalWithoutIdle = .milliseconds(30)
        let mailbox = try await Mailbox(FakeImapServer.plain, timing: timing)
        var events = mailbox.backend.events().makeAsyncIterator()
        #expect(await events.next() == .changed(.account))
        #expect(await events.next() == .changed(.account))
    }

    @Test func eventsStopWithTheReader() async throws {
        let mailbox = try await Mailbox()
        let reader = Task { for await _ in mailbox.backend.events() {} }
        try await eventually { mailbox.imap.idlers == 1 }
        reader.cancel()
        try await eventually { mailbox.imap.idlers == 0 }
    }
}
