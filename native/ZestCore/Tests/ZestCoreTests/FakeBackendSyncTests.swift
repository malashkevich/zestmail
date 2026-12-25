import Foundation
import Testing
import ZestCore

// The full FakeBackend protocol: change log, actions, sending, search, events, failures, the "outside world".
// Every test runs in both modes.

private let modes: [ContainerKind] = [.labels, .folders]
private let fixedNow = Date(timeIntervalSince1970: 1_766_300_000)

/// A backend and shortcuts to it.
private struct Fixture {
    let backend: FakeBackend
    let mode: ContainerKind

    init(_ mode: ContainerKind) {
        self.mode = mode
        backend = FakeBackend(mode: mode, dataset: .sample(now: fixedNow))
    }

    func id(_ role: MailboxRole) async throws -> RemoteMailboxID { try #require(await backend.mailboxID(for: role)) }
    func id(path: String) async throws -> RemoteMailboxID { try #require(await backend.mailboxID(forPath: path)) }

    /// The synchronization scope in which this container's changes are visible.
    func scope(_ mailbox: RemoteMailboxID) -> SyncScope { mode == .labels ? .account : .mailbox(mailbox) }

    func now(_ mailbox: RemoteMailboxID) async throws -> SyncCursor {
        try await backend.changes(in: scope(mailbox), since: nil, limit: 100).nextCursor
    }

    func changes(_ mailbox: RemoteMailboxID, since cursor: SyncCursor, limit: Int = 100) async throws -> ChangeBatch {
        try await backend.changes(in: scope(mailbox), since: cursor, limit: limit)
    }

    /// The first matching message of the container.
    func message(in mailbox: RemoteMailboxID, where matches: (RemoteHeader) -> Bool = { _ in true }) async throws
        -> RemoteHeader {
        try #require(await backend.headers(in: mailbox).first(where: matches))
    }

    /// The message after a possible move: by Message-ID, not by id.
    func current(_ header: RemoteHeader) async throws -> RemoteHeader {
        let ids = await backend.messageIDs(rfcMessageID: try #require(header.rfcMessageID))
        #expect(ids.count == 1)
        let id = try #require(ids.first)
        return try #require(await backend.header(for: id))
    }

    /// Counters agree with the messages, and membership with the rules of the mode.
    func expectConsistent(_ location: SourceLocation = #_sourceLocation) async throws {
        let state = await backend.headersByMailbox()
        for mailbox in try await backend.listMailboxes() {
            let headers = try #require(state[mailbox.id])
            #expect(mailbox.totalCount == headers.count, "\(mailbox.name)", sourceLocation: location)
            #expect(mailbox.unreadCount == headers.filter { !$0.isRead }.count, "\(mailbox.name)", sourceLocation: location)
        }
        let all = state.values.flatMap { $0 }
        if mode == .folders {
            #expect(all.allSatisfy { $0.mailboxes.count == 1 }, sourceLocation: location)
            #expect(Set(all.map(\.id)).count == all.count, sourceLocation: location)
        } else {
            let hiding = Set([try await id(.trash), try await id(.junk)])
            let flagged = try await id(.flagged), everything = try await id(.all)
            for header in all {
                let hidden = !hiding.isDisjoint(with: header.mailboxes)
                #expect(header.mailboxes.contains(everything) == !hidden, sourceLocation: location)
                #expect(header.mailboxes.contains(flagged) == (!hidden && header.isFlagged), sourceLocation: location)
            }
        }
    }
}

private func rfc822(_ lines: String..., body: String = "Body text") -> Data {
    Data((lines + ["", body]).joined(separator: "\r\n").utf8)
}

private func isBadRequest(_ error: any Error) -> Bool {
    if case BackendError.server(status: 400, _) = error { true } else { false }
}

@Suite("FakeBackend: changes")
struct FakeChangesTests {
    @Test(arguments: modes)
    func nilCursorMeansNow(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        try await f.backend.deliver(subject: "Before")
        let first = try await f.backend.changes(in: f.scope(inbox), since: nil, limit: 10)
        #expect(first.upserts.isEmpty && first.removals.isEmpty && !first.hasMore && !first.resetRequired)

        let id = try await f.backend.deliver(subject: "After")
        let next = try await f.changes(inbox, since: first.nextCursor)
        #expect(next.upserts.map(\.id) == [id])
        #expect(next.upserts.first?.subject == "After")
        #expect(next.upserts.first == (await f.backend.header(for: id)))
        // What has been read does not come a second time, and an old cursor can be repeated.
        #expect(try await f.changes(inbox, since: next.nextCursor).upserts.isEmpty)
        #expect(try await f.changes(inbox, since: first.nextCursor).upserts.map(\.id) == [id])
    }

    @Test(arguments: modes)
    func pagesWithLimit(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        var cursor = try await f.now(inbox)
        var expected: [RemoteMessageID] = []
        for index in 0..<5 { expected.append(try await f.backend.deliver(subject: "New \(index)")) }

        var received: [RemoteMessageID] = [], sizes: [Int] = [], more: [Bool] = []
        repeat {
            let batch = try await f.changes(inbox, since: cursor, limit: 2)
            received += batch.upserts.map(\.id)
            sizes.append(batch.upserts.count)
            more.append(batch.hasMore)
            cursor = batch.nextCursor
        } while more.last == true && more.count < 10
        #expect(received == expected)
        #expect(sizes == [2, 2, 1])
        #expect(more == [true, true, false])
    }

    @Test(arguments: modes)
    func coalescesChangesOfOneMessage(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        let cursor = try await f.now(inbox)
        let id = try await f.backend.deliver(subject: "Busy")
        try await f.backend.remoteSetRead(id, true)
        try await f.backend.remoteSetFlagged(id, true)
        try await f.backend.remoteSetRead(id, false)
        let batch = try await f.changes(inbox, since: cursor, limit: 1)
        #expect(batch.upserts.count == 1 && !batch.hasMore)
        #expect(batch.upserts.first?.isFlagged == true && batch.upserts.first?.isRead == false)
    }

    /// The engine could have seen the message through `page` between the cursor and `changes`, so the removal
    /// is reported.
    @Test(arguments: modes)
    func createdAndDeletedIsReportedAsRemoval(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        let cursor = try await f.now(inbox)
        let id = try await f.backend.deliver(subject: "Ghost")
        try await f.backend.remoteDelete(id)
        let batch = try await f.changes(inbox, since: cursor)
        #expect(batch.upserts.isEmpty)
        #expect(batch.removals == [id])
    }

    @Test(arguments: modes)
    func expiredHistoryRequiresReset(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        let old = try await f.now(inbox)
        try await f.backend.deliver(subject: "Lost")
        let fresh = try await f.now(inbox)
        await f.backend.expireHistory()
        for cursor in [old, fresh] {
            let batch = try await f.changes(inbox, since: cursor)
            #expect(batch.resetRequired && !batch.hasMore)
            #expect(batch.upserts.isEmpty && batch.removals.isEmpty)
        }
        let restarted = try await f.now(inbox)
        let id = try await f.backend.deliver(subject: "Found")
        let batch = try await f.changes(inbox, since: restarted)
        #expect(!batch.resetRequired && batch.upserts.map(\.id) == [id])
    }

    @Test(arguments: modes)
    func cursorOfAnotherInstanceRequiresReset(_ mode: ContainerKind) async throws {
        let first = Fixture(mode), second = Fixture(mode)
        let inbox = try await first.id(.inbox)
        let cursor = try await first.now(inbox)
        #expect(try await second.changes(inbox, since: cursor).resetRequired)
    }

    @Test(arguments: modes)
    func rejectsMalformedCursorAndWrongScope(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        for data in [Data(), Data("garbage".utf8), Data("{}".utf8)] {
            await #expect(performing: { _ = try await f.changes(inbox, since: SyncCursor(rawValue: data)) },
                          throws: isBadRequest)
        }
        let wrong: SyncScope = mode == .labels ? .mailbox(inbox) : .account
        await #expect(performing: { _ = try await f.backend.changes(in: wrong, since: nil, limit: 1) },
                      throws: isBadRequest)
        if mode == .folders {
            // One folder's cursor does not fit another, an unknown folder is a separate error.
            let cursor = try await f.now(inbox), sent = try await f.id(.sent)
            await #expect(performing: { _ = try await f.changes(sent, since: cursor) }, throws: isBadRequest)
            await #expect(throws: BackendError.notFound) { _ = try await f.now(RemoteMailboxID("nope")) }
        }
    }

    @Test(arguments: modes)
    func foldersReportOnlyTheirOwnChanges(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), sent = try await f.id(.sent)
        let cursor = try await f.now(sent)
        try await f.backend.deliver(subject: "Inbox only", to: inbox)
        #expect(try await f.changes(sent, since: cursor).upserts.count == (mode == .labels ? 1 : 0))
    }
}

@Suite("FakeBackend: apply")
struct FakeApplyTests {
    @Test(arguments: modes)
    func readAndFlagged(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        let target = try await f.message(in: inbox) { !$0.isRead && !$0.isFlagged }
        let cursor = try await f.now(inbox)
        try await f.backend.apply(.setRead([target.id], true))
        try await f.backend.apply(.setFlagged([target.id], true))
        let batch = try await f.changes(inbox, since: cursor)
        let updated = try #require(batch.upserts.first)
        #expect(batch.upserts.count == 1 && updated.id == target.id && updated.isRead && updated.isFlagged)
        try await f.expectConsistent()

        try await f.backend.apply(.setFlagged([target.id], false))
        #expect(await f.backend.header(for: target.id)?.mailboxes == target.mailboxes)
        try await f.expectConsistent()
    }

    @Test(arguments: modes)
    func archive(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        let target = try await f.message(in: inbox)
        let cursor = try await f.now(inbox)
        try await f.backend.apply(.archive([target.id]))
        let after = try await f.current(target)
        let batch = try await f.changes(inbox, since: cursor)
        switch mode {
        case .labels:
            #expect(after.id == target.id)
            #expect(Set(after.mailboxes) == Set(target.mailboxes).subtracting([inbox]))
            #expect(batch.upserts == [after] && batch.removals.isEmpty)
        case .folders:
            #expect(after.mailboxes == [try await f.id(.archive)])
            #expect(batch.upserts.isEmpty && batch.removals == [target.id])
        }
        try await f.expectConsistent()
    }

    @Test(arguments: modes)
    func trash(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), trash = try await f.id(.trash)
        let target = try await f.message(in: inbox) { $0.isFlagged }
        try await f.backend.apply(.trash([target.id]))
        let after = try await f.current(target)
        #expect(after.mailboxes == [trash])
        #expect(after.isFlagged)
        #expect((after.id == target.id) == (mode == .labels))
        try await f.expectConsistent()

        // Back out of Trash.
        try await f.backend.apply(.move([after.id], to: inbox))
        let restored = try await f.current(target)
        #expect(restored.mailboxes.contains(inbox) && !restored.mailboxes.contains(trash))
        try await f.expectConsistent()
    }

    @Test(arguments: modes)
    func move(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), work = try await f.id(path: "Work")
        let target = try await f.message(in: inbox) { !$0.mailboxes.contains(work) }
        let source = try await f.now(inbox), destination = try await f.now(work)
        try await f.backend.apply(.move([target.id], to: work))
        let after = try await f.current(target)
        switch mode {
        case .labels:
            #expect(after.id == target.id)
            #expect(Set(after.mailboxes) == Set(target.mailboxes).subtracting([inbox]).union([work]))
        case .folders:
            #expect(after.id != target.id)
            #expect(after.rfcMessageID == target.rfcMessageID)
            #expect(after.mailboxes == [work])
            #expect(await f.backend.header(for: target.id) == nil)
            #expect(try await f.changes(inbox, since: source).removals == [target.id])
            #expect(try await f.changes(work, since: destination).upserts == [after])
            // The message is the same.
            #expect(after.size == target.size && after.subject == target.subject && after.date == target.date)
        }
        try await f.expectConsistent()
        await #expect(throws: BackendError.notFound) {
            try await f.backend.apply(.move([after.id], to: RemoteMailboxID("nope")))
        }
    }

    @Test(arguments: modes)
    func addAndRemoveLabel(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), work = try await f.id(path: "Work")
        let target = try await f.message(in: inbox) { !$0.mailboxes.contains(work) && !$0.isFlagged }
        if mode == .folders {
            await #expect(performing: { try await f.backend.apply(.addToMailbox([target.id], work)) }, throws: isBadRequest)
            await #expect(performing: { try await f.backend.apply(.removeFromMailbox([target.id], inbox)) },
                          throws: isBadRequest)
            #expect(await f.backend.header(for: target.id) == target)
            return
        }
        try await f.backend.apply(.addToMailbox([target.id], work))
        #expect(await f.backend.header(for: target.id).map { Set($0.mailboxes) } == Set(target.mailboxes).union([work]))
        try await f.expectConsistent()
        try await f.backend.apply(.removeFromMailbox([target.id], work))
        #expect(await f.backend.header(for: target.id) == target)

        // The "Flagged" label and the attribute are the same thing.
        let flagged = try await f.id(.flagged)
        try await f.backend.apply(.addToMailbox([target.id], flagged))
        #expect(await f.backend.header(for: target.id)?.isFlagged == true)
        try await f.backend.apply(.removeFromMailbox([target.id], flagged))
        #expect(await f.backend.header(for: target.id)?.isFlagged == false)
        try await f.expectConsistent()

        let everything = try await f.id(.all)
        await #expect(performing: { try await f.backend.apply(.removeFromMailbox([target.id], everything)) },
                      throws: isBadRequest)
    }

    @Test(arguments: modes)
    func isIdempotentAndSkipsMissing(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), work = try await f.id(path: "Work")
        let ids = await f.backend.headers(in: inbox).prefix(6).map(\.id)
        let gone = RemoteMessageID("gone")
        var mutations: [Mutation] = [
            .setRead([ids[0], gone], true), .setFlagged([ids[1], gone], true), .archive([ids[2], gone]),
            .trash([ids[3], gone]), .move([ids[4], gone], to: work),
        ]
        if mode == .labels {
            mutations += [.addToMailbox([ids[5], gone], work), .removeFromMailbox([ids[5], gone], inbox)]
        }
        for mutation in mutations {
            try await f.backend.apply(mutation)
            let state = await f.backend.headersByMailbox()
            let cursor = try await f.now(inbox)
            try await f.backend.apply(mutation)
            #expect(await f.backend.headersByMailbox() == state, "\(mutation)")
            // A repeat creates no log entries either.
            let batch = try await f.changes(inbox, since: cursor)
            #expect(batch.upserts.isEmpty && batch.removals.isEmpty, "\(mutation)")
            try await f.expectConsistent()
        }
        #expect(await f.backend.appliedMutations() == mutations.flatMap { [$0, $0] })
    }
}

@Suite("FakeBackend: send, drafts, search")
struct FakeSendSearchTests {
    @Test(arguments: modes)
    func sendReply(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), sent = try await f.id(.sent), inbox = try await f.id(.inbox)
        let original = try await f.message(in: inbox)
        let cursor = try await f.now(sent)
        let raw = rfc822(
            "Message-ID: <reply-1@test.example>", "Date: Sun, 21 Dec 2025 10:00:00 +0200",
            "From: =?UTF-8?B?\(Data("Алекс".utf8).base64EncodedString())?= <alex@zestmail.example>",
            "To: \"Raman, Priya\" <priya@northwind.example>, bob@example.com",
            "Subject: =?UTF-8?Q?Re:_Caf=C3=A9?=", "In-Reply-To: <\(original.rfcMessageID ?? "")>",
            "Content-Type: multipart/mixed; boundary=\"b1\"",
            body: "--b1\r\nContent-Type: text/plain\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\nSee you =E2=98=95 so=\r\non\r\n"
                + "--b1\r\nContent-Disposition: attachment; filename=\"a.txt\"\r\n\r\nx\r\n--b1--\r\n")
        let id = try await f.backend.send(raw, replyingTo: original.threadID)
        let header = try #require(await f.backend.header(for: id))
        #expect(header.mailboxes.contains(sent))
        #expect(header.rfcMessageID == "reply-1@test.example")
        #expect(header.inReplyTo == original.rfcMessageID)
        #expect(header.threadID == original.threadID)
        #expect((header.threadID != nil) == f.backend.capabilities.serverThreads)
        #expect(header.from == [EmailAddress(name: "Алекс", email: "alex@zestmail.example")])
        #expect(header.to == [EmailAddress(name: "Raman, Priya", email: "priya@northwind.example"),
                              EmailAddress(email: "bob@example.com")])
        #expect(header.subject == "Re: Café")
        #expect(header.preview.contains("See you ☕ soon"))
        #expect(header.date == Date(timeIntervalSince1970: 1_766_304_000))
        #expect(header.isRead && !header.isDraft && header.hasAttachments)
        #expect(header.size == raw.count)
        #expect(try await f.backend.fetchRaw(id) == raw)
        #expect(try await f.changes(sent, since: cursor).upserts == [header])
        try await f.expectConsistent()
    }

    @Test(arguments: modes)
    func sendWithoutThreadAndBadInput(_ mode: ContainerKind) async throws {
        let f = Fixture(mode)
        let id = try await f.backend.send(rfc822("To: bob@example.com", "Subject: Plain"), replyingTo: nil)
        let header = try #require(await f.backend.header(for: id))
        let messageID = try #require(header.rfcMessageID)
        let raw = String(decoding: try await f.backend.fetchRaw(id), as: UTF8.self)
        #expect(raw.contains("Message-ID: <\(messageID)>"))
        #expect(header.from.first?.email == "alex@zestmail.example")
        await #expect(performing: { _ = try await f.backend.send(Data(), replyingTo: nil) }, throws: isBadRequest)
        if mode == .labels {
            await #expect(throws: BackendError.notFound) {
                _ = try await f.backend.send(rfc822("Subject: x"), replyingTo: RemoteThreadID("nope"))
            }
        }
    }

    @Test(arguments: modes)
    func saveAndReplaceDraft(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), drafts = try await f.id(.drafts)
        let count = await f.backend.headers(in: drafts).count
        let cursor = try await f.now(drafts)
        let first = try await f.backend.saveDraft(rfc822("Message-ID: <d@test>", "Subject: One"), replacing: nil)
        let old = try #require(await f.backend.header(for: first))
        #expect(old.isDraft && old.mailboxes.contains(drafts))

        let second = try await f.backend.saveDraft(rfc822("Message-ID: <d@test>", "Subject: Two"), replacing: first)
        #expect(second != first)
        #expect(await f.backend.header(for: first) == nil)
        let new = try #require(await f.backend.header(for: second))
        #expect(new.subject == "Two" && new.threadID == old.threadID)
        #expect(await f.backend.headers(in: drafts).count == count + 1)
        let batch = try await f.changes(drafts, since: cursor)
        #expect(batch.upserts == [new] && batch.removals == [first])

        // The draft being replaced is already gone: simply create a new one. A non-draft cannot be replaced.
        _ = try await f.backend.saveDraft(rfc822("Subject: Three"), replacing: first)
        #expect(await f.backend.headers(in: drafts).count == count + 2)
        let inbox = try await f.message(in: try await f.id(.inbox))
        await #expect(performing: { _ = try await f.backend.saveDraft(rfc822("Subject: x"), replacing: inbox.id) },
                      throws: isBadRequest)
        #expect(await f.backend.headers(in: drafts).count == count + 2)
        try await f.expectConsistent()
    }

    @Test(arguments: modes)
    func search(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), work = try await f.id(path: "Work")
        await f.backend.setSearchPageSize(2)
        var expected: [RemoteMessageID] = []
        expected.append(try await f.backend.deliver(subject: "Zebra-Token here"))
        expected.append(try await f.backend.deliver(from: EmailAddress(name: "ZEBRA-token", email: "z@x.example"), subject: "a"))
        expected.append(try await f.backend.deliver(subject: "b", text: "in the zebra-TOKEN body", to: work))

        var found: [RemoteMessageID] = [], token: PageToken?, pages = 0
        repeat {
            let page = try await f.backend.search(RemoteQuery(text: "zebra-token"), page: token)
            found += page.ids
            token = page.nextToken
            pages += 1
        } while token != nil && pages < 10
        #expect(found == expected.reversed())
        #expect(pages == 2)

        let filtered = try await f.backend.search(RemoteQuery(text: "zebra-token", mailbox: inbox), page: nil)
        #expect(Set(filtered.ids) == Set(expected.prefix(2)))
        #expect(try await f.backend.search(RemoteQuery(text: "no such text"), page: nil).ids.isEmpty)
        await #expect(throws: BackendError.notFound) {
            _ = try await f.backend.search(RemoteQuery(text: "a", mailbox: RemoteMailboxID("nope")), page: nil)
        }
    }

    @Test(arguments: modes)
    func searchSkipsTrashAndSpamUnlessAsked(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), trash = try await f.id(.trash), junk = try await f.id(.junk)
        let kept = try await f.backend.deliver(subject: "Quokka one")
        _ = try await f.backend.deliver(subject: "Quokka two", to: trash)
        _ = try await f.backend.deliver(subject: "Quokka three", to: junk)
        #expect(try await f.backend.search(RemoteQuery(text: "quokka"), page: nil).ids == [kept])
        #expect(try await f.backend.search(RemoteQuery(text: "quokka", mailbox: trash), page: nil).ids.count == 1)
        #expect(try await f.backend.search(RemoteQuery(text: "quokka", mailbox: junk), page: nil).ids.count == 1)
    }

    /// The words can be in different places of the message, the order does not matter.
    @Test(arguments: modes)
    func searchByWordsAndPerson(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), ann = EmailAddress(name: "Quokka Ann", email: "quokka@x.example")
        let id = try await f.backend.deliver(from: ann, subject: "Contract")
        func found(_ text: String, _ role: ParticipantRole? = nil) async throws -> [RemoteMessageID] {
            let person = role.map { RemoteQuery.Participant(email: "QUOKKA@x.example", role: $0) }
            return try await f.backend.search(RemoteQuery(text: text, participant: person), page: nil).ids
        }
        #expect(try await found("contract quokka") == [id])
        #expect(try await found("contract missing-word").isEmpty)
        #expect(try await found("", .from) == [id])
        #expect(try await found("", .with) == [id])
        #expect(try await found("", .to).isEmpty)
        #expect(try await f.backend.fetchHeaders([RemoteMessageID("gone"), id]).map(\.id) == [id])
    }
}

@Suite("FakeBackend: events", .timeLimit(.minutes(1)))
struct FakeEventsTests {
    @Test(arguments: modes)
    func everyStreamGetsExternalChanges(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), work = try await f.id(path: "Work")
        var first = f.backend.events().makeAsyncIterator(), second = f.backend.events().makeAsyncIterator()
        #expect(f.backend.eventListenerCount == 2)
        let id = try await f.backend.deliver(subject: "Ping")
        #expect(await first.next() == .changed(f.scope(inbox)))
        #expect(await second.next() == .changed(f.scope(inbox)))

        try await f.backend.remoteMove(id, to: work)
        // Folders: events about both folders. Labels: one for the account.
        #expect(await first.next() == .changed(f.scope(inbox)))
        if mode == .folders { #expect(await first.next() == .changed(.mailbox(work))) }
    }

    @Test(arguments: modes)
    func policyControlsOwnChanges(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), sent = try await f.id(.sent)
        let target = try await f.message(in: inbox) { !$0.isRead }
        var iterator = f.backend.events().makeAsyncIterator()
        try await f.backend.apply(.setRead([target.id], true)) // silent by default
        await f.backend.setEventPolicy(.never)
        try await f.backend.deliver(subject: "Silent")
        await f.backend.setEventPolicy(.all)
        _ = try await f.backend.send(rfc822("Subject: Loud"), replyingTo: nil)
        #expect(await iterator.next() == .changed(f.scope(sent)))

        // An action that changed nothing gives no event.
        try await f.backend.apply(.setRead([target.id], true))
        try await f.backend.apply(.setRead([target.id], false))
        #expect(await iterator.next() == .changed(f.scope(inbox)))
    }

    @Test(arguments: modes)
    func streamEndsOnCancelAndRelease(_ mode: ContainerKind) async throws {
        let f = Fixture(mode)
        let stream = f.backend.events()
        let reader = Task { for await _ in stream {} }
        #expect(f.backend.eventListenerCount == 1)
        reader.cancel()
        await reader.value
        #expect(f.backend.eventListenerCount == 0)
        // A stream nobody read does not stay subscribed.
        _ = f.backend.events()
        #expect(f.backend.eventListenerCount == 0)
    }

    @Test(arguments: modes)
    func streamEndsWithBackend(_ mode: ContainerKind) async throws {
        var backend: FakeBackend? = FakeBackend(mode: mode, dataset: .sample(now: fixedNow))
        let stream = try #require(backend?.events())
        backend = nil
        for await _ in stream {}
    }
}

@Suite("FakeBackend: failures")
struct FakeFailureTests {
    private func call(_ operation: FakeOperation, _ f: Fixture) async throws {
        let inbox = try await f.id(.inbox)
        switch operation {
        case .listMailboxes: _ = try await f.backend.listMailboxes()
        case .changes: _ = try await f.now(inbox)
        case .page: _ = try await f.backend.page(of: inbox, before: nil, limit: 1)
        case .fetchRaw: _ = try await f.backend.fetchRaw(try await f.message(in: inbox).id)
        case .apply: try await f.backend.apply(.setRead([try await f.message(in: inbox).id], true))
        case .send: _ = try await f.backend.send(rfc822("Subject: s"), replyingTo: nil)
        case .findSent: _ = try await f.backend.findSent(rfcMessageID: "none@test")
        case .deleteDraft: try await f.backend.deleteDraft(RemoteMessageID("none"))
        case .saveDraft: _ = try await f.backend.saveDraft(rfc822("Subject: d"), replacing: nil)
        case .search: _ = try await f.backend.search(RemoteQuery(text: "a"), page: nil)
        case .fetchHeaders: _ = try await f.backend.fetchHeaders([])
        case .fetchListHeaders: _ = try await f.backend.fetchListHeaders([])
        case .saveSentCopy: try await f.backend.saveSentCopy(rfc822("Subject: c"))
        case .createMailbox: _ = try await f.backend.createMailbox(named: "New \(UUID())", in: nil)
        case .renameMailbox: try await f.backend.renameMailbox(f.backend.addMailbox(path: "Old \(UUID())"), named: "Renamed \(UUID())")
        case .deleteMailbox: try await f.backend.deleteMailbox(RemoteMailboxID("none"))
        case .thread: _ = try await f.backend.messages(inThread: f.backend.headersByMailbox().values.joined().lazy.compactMap(\.threadID).first ?? RemoteThreadID("none"))
        }
    }

    @Test func sentCopyIsSavedOnce() async throws {
        let f = Fixture(.folders), message = rfc822("Subject: Copy\r\nMessage-ID: <copy@test>")
        await f.backend.setSavesSentCopies(false)
        _ = try await f.backend.send(message, replyingTo: nil)
        #expect(try await f.backend.findSent(rfcMessageID: "copy@test") == nil)
        for _ in 0..<2 { try await f.backend.saveSentCopy(message) }
        let id = try #require(try await f.backend.findSent(rfcMessageID: "copy@test"))
        #expect(await f.backend.messageIDs(rfcMessageID: "copy@test") == [id])
        #expect(try await f.backend.fetchRaw(id) == message)
        // `send` puts the copy there itself by default.
        await f.backend.setSavesSentCopies(true)
        let other = rfc822("Subject: Other\r\nMessage-ID: <other@test>")
        _ = try await f.backend.send(other, replyingTo: nil)
        try await f.backend.saveSentCopy(other)
        #expect(await f.backend.messageIDs(rfcMessageID: "other@test").count == 1)
    }

    @Test(arguments: modes, FakeOperation.allCases)
    func everyOperationFailsOnDemand(_ mode: ContainerKind, _ operation: FakeOperation) async throws {
        let f = Fixture(mode)
        await f.backend.injectFailure(.offline, for: operation, count: 2)
        for _ in 0..<2 { await #expect(throws: BackendError.offline) { try await call(operation, f) } }
        try await call(operation, f)
        #expect(await f.backend.callCount(operation) == 3)

        await f.backend.setPersistentFailure(.authenticationRequired)
        for _ in 0..<3 {
            await #expect(throws: BackendError.authenticationRequired) { try await call(operation, f) }
        }
        await f.backend.clearFailures()
        try await call(operation, f)
        #expect(await f.backend.callCount(operation) == 7)
        await f.backend.resetCallCounts()
        #expect(await f.backend.callCount(operation) == 0)
    }

    @Test(arguments: modes)
    func failureBeforeAndAfterEffect(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        let target = try await f.message(in: inbox)
        let rejected = BackendError.server(status: 403, message: "Rejected")
        await f.backend.setPersistentFailure(rejected, for: [.apply])
        await #expect(throws: rejected) { try await f.backend.apply(.archive([target.id])) }
        #expect(await f.backend.header(for: target.id) == target)
        _ = try await f.backend.listMailboxes() // the other methods work
        await f.backend.setPersistentFailure(nil, for: [.apply])

        // The response was lost: the action was performed, a repeat is safe.
        await f.backend.injectFailure(.offline, for: .apply, phase: .afterEffect)
        await #expect(throws: BackendError.offline) { try await f.backend.apply(.archive([target.id])) }
        let after = try await f.current(target)
        #expect(!after.mailboxes.contains(inbox))
        try await f.backend.apply(.archive([target.id]))
        #expect(try await f.current(target) == after)
    }
}

@Suite("FakeBackend: outside world")
struct FakeOutsideWorldTests {
    @Test(arguments: modes)
    func deliverReply(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox)
        let parent = try await f.message(in: inbox)
        let id = try await f.backend.deliver(subject: "Re", replyingTo: parent.id)
        let header = try #require(await f.backend.header(for: id))
        #expect(header.references.last == parent.rfcMessageID && header.threadID == parent.threadID)
        #expect(!header.isRead && header.date > parent.date)
        #expect(await f.backend.headers(in: inbox).first?.id == id)
        #expect(try await f.backend.page(of: inbox, before: nil, limit: 1).headers.first?.id == id)
        #expect(try await f.backend.fetchRaw(id).count == header.size)

        // Two messages with one Message-ID are quite common.
        let copy = try await f.backend.deliver(subject: "Re", rfcMessageID: header.rfcMessageID, to: try await f.id(.junk))
        #expect(Set(await f.backend.messageIDs(rfcMessageID: header.rfcMessageID ?? "")) == [id, copy])
        try await f.expectConsistent()
        await #expect(throws: BackendError.notFound) {
            try await f.backend.deliver(subject: "x", to: RemoteMailboxID("nope"))
        }
    }

    @Test(arguments: modes)
    func otherClientChangesShowUp(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), work = try await f.id(path: "Work")
        let ids = await f.backend.headers(in: inbox).filter { !$0.isRead && !$0.isFlagged }.prefix(4).map(\.id)
        let cursor = try await f.now(inbox)
        try await f.backend.remoteSetRead(ids[0], true)
        try await f.backend.remoteSetFlagged(ids[1], true)
        try await f.backend.remoteDelete(ids[2])
        let moved = try await f.backend.remoteMove(ids[3], to: work)
        #expect((moved == ids[3]) == (mode == .labels))

        let batch = try await f.changes(inbox, since: cursor)
        #expect(batch.upserts.first { $0.id == ids[0] }?.isRead == true)
        #expect(batch.upserts.first { $0.id == ids[1] }?.isFlagged == true)
        #expect(batch.removals == (mode == .labels ? [ids[2]] : [ids[2], ids[3]]))
        #expect(batch.upserts.contains { $0.id == moved } == (mode == .labels))
        #expect(await f.backend.header(for: moved)?.mailboxes.contains(work) == true)
        #expect(await f.backend.callCount(.apply) == 0)
        try await f.expectConsistent()
        await #expect(throws: BackendError.notFound) { try await f.backend.remoteDelete(ids[2]) }
    }

    @Test(arguments: modes)
    func addAndRemoveMailbox(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), work = try await f.id(path: "Work")
        let id = try await f.backend.addMailbox(path: "Work/New")
        let listed = try #require(try await f.backend.listMailboxes().first { $0.id == id })
        #expect(listed.name == "New" && listed.parentID == work && listed.totalCount == 0 && listed.role == nil)
        await #expect(performing: { try await f.backend.addMailbox(path: "Work/New") }, throws: isBadRequest)
        await #expect(throws: BackendError.notFound) { try await f.backend.addMailbox(path: "Nope/New") }
        await #expect(performing: { try await f.backend.removeMailbox(try await f.id(.inbox)) }, throws: isBadRequest)

        let message = try await f.backend.deliver(subject: "Inside", to: id)
        let cursor = try await f.now(id)
        try await f.backend.removeMailbox(work)
        let names = Set(try await f.backend.listMailboxes().map(\.name))
        #expect(names.isDisjoint(with: ["Work", "New", "Projects"]))
        switch mode {
        case .labels:
            #expect(await f.backend.header(for: message)?.mailboxes == [try await f.id(.all)])
            #expect(try await f.changes(id, since: cursor).upserts.contains { $0.id == message })
        case .folders:
            #expect(await f.backend.header(for: message) == nil)
            await #expect(throws: BackendError.notFound) { _ = try await f.changes(id, since: cursor) }
            // A folder with the same name is a different folder: the old cursor is not valid, message ids are
            // not reused.
            try await f.backend.addMailbox(path: "Work")
            #expect(try await f.backend.addMailbox(path: "Work/New") == id)
            #expect(try await f.changes(id, since: cursor).resetRequired)
            #expect(try await f.backend.deliver(subject: "Again", to: id) != message)
        }
        try await f.expectConsistent()
    }

    @Test(arguments: modes)
    func renameMailbox(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), work = try await f.id(path: "Work"), projects = try await f.id(path: "Work/Projects")
        let before = await f.backend.headers(in: work)
        #expect(!before.isEmpty)
        let renamed = try await f.backend.renameMailbox(work, to: "Office")
        let listed = try await f.backend.listMailboxes()
        #expect(listed.first { $0.id == renamed }?.name == "Office")
        #expect(listed.first { $0.name == "Projects" }?.parentID == renamed)
        #expect(await f.backend.mailboxID(forPath: "Work") == nil)
        #expect(await f.backend.mailboxID(forPath: "Office/Projects") != nil)
        #expect((renamed == work) == (mode == .labels))
        #expect(listed.contains { $0.id == projects } == (mode == .labels))
        let after = await f.backend.headers(in: renamed)
        #expect(Set(after.map(\.rfcMessageID)) == Set(before.map(\.rfcMessageID)))
        #expect((Set(after.map(\.id)) == Set(before.map(\.id))) == (mode == .labels))
        try await f.expectConsistent()
    }

    @Test(arguments: modes)
    func renumberMailbox(_ mode: ContainerKind) async throws {
        let f = Fixture(mode), inbox = try await f.id(.inbox), sent = try await f.id(.sent)
        guard mode == .folders else {
            await #expect(performing: { try await f.backend.renumberMailbox(inbox) }, throws: isBadRequest)
            return
        }
        let before = await f.backend.headers(in: inbox)
        let cursor = try await f.now(inbox), other = try await f.now(sent)
        let mapping = try await f.backend.renumberMailbox(inbox)
        let after = await f.backend.headers(in: inbox)
        #expect(before.map { mapping[$0.id] } == after.map(\.id))
        #expect(before.map(\.rfcMessageID) == after.map(\.rfcMessageID))
        #expect(Set(before.map(\.id)).isDisjoint(with: after.map(\.id)))
        #expect(try await f.changes(inbox, since: cursor).resetRequired)
        #expect(try await !f.changes(sent, since: other).resetRequired)
        try await f.expectConsistent()
    }
}
