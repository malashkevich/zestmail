import Foundation
import Testing
import ZestCore
@testable import ZestStore
@testable import ZestEngine

/// Answering invitations, from the grid and from a message.
struct InvitationTests {
    private static let main = RemoteCalendarID("main"), team = RemoteCalendarID("team")
    private static let first = CalendarDay(year: 2090, month: 1, day: 2).start(in: .gmt).addingTimeInterval(9 * 3600)
    private func at(_ day: Int, _ hour: Int = 0) -> Date { Self.first.addingTimeInterval(TimeInterval(day * 86_400 + hour * 3600)) }
    private func time(_ day: Int, _ hour: Int = 0) -> EventTime { .timed(start: at(day, hour), end: at(day, hour + 1), timeZone: "UTC") }

    private func guests(_ mine: AttendeeResponse) -> [EventAttendee] {
        [EventAttendee(email: "ann@example.com", name: "Ann", response: .accepted, isOrganizer: true), EventAttendee(email: "me@example.com", response: mine, isSelf: true)]
    }
    private func event(_ response: AttendeeResponse = .needsAction, recurrence: [String] = []) -> RemoteEvent {
        RemoteEvent(id: .init("e"), title: "E", time: time(0), recurrence: recurrence, organizer: ann, attendees: guests(response))
    }
    private func series(_ response: AttendeeResponse = .needsAction) -> RemoteEvent { event(response, recurrence: ["RRULE:FREQ=DAILY;COUNT=5"]) }
    private func exception(_ day: Int, _ response: AttendeeResponse) -> RemoteEvent {
        RemoteEvent(id: .init("e\(day)"), title: "E", time: time(day, 3), masterID: .init("e"), originalStart: .instant(at(day)), organizer: ann, attendees: guests(response))
    }

    private struct App {
        let store: Store, backend: FakeCalendarBackend, engine: CalendarEngine, account: AccountID

        init(_ backend: FakeCalendarBackend, store: Store? = nil, account: AccountID? = nil, sync: Bool = true) async throws {
            self.store = try store ?? Store.inMemory()
            if let account { self.account = account } else { self.account = try await self.store.openAccount(kind: "fake", email: owner.email) }
            self.backend = backend
            engine = CalendarEngine(store: self.store, account: self.account, backend: backend)
            if sync { await engine.refresh() }
        }

        func grid() async throws -> [EventOccurrence] {
            try await store.occurrences(in: DateInterval(start: InvitationTests.first, duration: 6 * 86_400), zone: .gmt).fetch()
        }
        /// The answers on the grid, by start.
        func answers() async throws -> [AttendeeResponse?] { try await grid().map(\.myResponse) }

        func synced() async throws -> [AttendeeResponse?] {
            await engine.refresh()
            #expect(engine.status.lastWriteFailure == nil && engine.status.problem == nil)
            #expect(try await !store.hasCalendarWrites(account: account))
            let elsewhere = try await App(backend).answers()
            #expect(try await answers() == elsewhere)
            return elsewhere
        }
    }

    private func server(_ events: [RemoteEvent]) -> FakeCalendarBackend {
        FakeCalendarBackend(calendars: [RemoteCalendar(id: Self.main, name: "Main", isPrimary: true, canEdit: true),
                                        RemoteCalendar(id: Self.team, name: "Team", canEdit: true)], events: [Self.main: events])
    }

    @Test func anAnswerChangesOnlyTheOwnersEntry() async throws {
        let app = try await App(server([event()]))
        let undo = try await app.engine.respond(to: try await app.grid()[0], .accepted, comment: "See you")
        #expect(try await app.answers() == [.accepted])
        #expect(try await app.synced() == [.accepted])
        var saved = try #require(await app.backend.events(in: Self.main).first).attendees
        #expect(saved.map(\.response) == [.accepted, .accepted] && saved.map(\.comment) == [nil, "See you"])
        #expect(await app.backend.writes.map(\.notify) == [.all])

        // The comment stays unless it is changed.
        try await app.engine.respond(to: try await app.grid()[0], .tentative)
        #expect(try await app.synced() == [.tentative])
        saved = try #require(await app.backend.events(in: Self.main).first).attendees
        #expect(saved[1].comment == "See you")

        try await app.engine.undo(undo)
        #expect(try await app.synced() == [.needsAction])
        saved = try #require(await app.backend.events(in: Self.main).first).attendees
        #expect(saved[1].comment == nil && saved[0].name == "Ann")
    }

    @Test func offlineAnswersAreJoinedAndCanBeTakenBack() async throws {
        let app = try await App(server([event()]))
        await app.backend.fail(with: CalendarError.unreachable)
        try await app.engine.respond(to: try await app.grid()[0], .accepted)
        await app.engine.refresh()
        let second = try await app.engine.respond(to: try await app.grid()[0], .declined, comment: "No")
        #expect(try await app.answers() == [.declined])
        try await app.engine.undo(second)
        #expect(try await app.answers() == [.accepted])
        try await app.engine.respond(to: try await app.grid()[0], .tentative)
        await app.backend.fail(with: nil)
        #expect(try await app.synced() == [.tentative])
        #expect(await app.backend.writes.count == 1)
        // The same answer again is not sent.
        try await app.engine.respond(to: try await app.grid()[0], .tentative)
        #expect(try await !app.store.hasCalendarWrites(account: app.account))
    }

    @Test func anAnswerIsSentApartFromOtherChangesAndBeforeADeletion() async throws {
        let app = try await App(server([event()]))
        try await app.engine.respond(to: try await app.grid()[0], .declined)
        try await app.engine.update(try await app.grid()[0], EventPatch(isTransparent: true))
        try await app.engine.delete(try await app.grid()[0])
        #expect(try await app.synced() == [])
        let kinds = await app.backend.writes.map { write in
            switch write.action {
            case let .patch(_, patch): patch.isTransparent == nil ? "answer" : "patch"
            case .delete: "delete"
            default: "other"
            }
        }
        #expect(kinds.first == "answer" && kinds.last == "delete" && !kinds.contains("other"))
    }

    @Test func oneOccurrenceOrTheWholeSeries() async throws {
        let app = try await App(server([series()]))
        try await app.engine.respond(to: try await app.grid()[1], .declined)
        #expect(try await app.answers() == [.needsAction, .declined, .needsAction, .needsAction, .needsAction])
        #expect(try await app.synced() == [.needsAction, .declined, .needsAction, .needsAction, .needsAction])
        // The occurrence answered by itself keeps its answer.
        let undo = try await app.engine.respond(to: try await app.grid()[0], .accepted, wholeSeries: true)
        #expect(try await app.answers() == [.accepted, .declined, .accepted, .accepted, .accepted])
        #expect(try await app.synced() == [.accepted, .declined, .accepted, .accepted, .accepted])
        try await app.engine.undo(undo)
        #expect(try await app.synced() == [.needsAction, .declined, .needsAction, .needsAction, .needsAction])
        // Unless it is the one the user is looking at.
        try await app.engine.respond(to: try await app.grid()[1], .tentative, wholeSeries: true)
        #expect(try await app.synced() == [.tentative, .tentative, .tentative, .tentative, .tentative])
    }

    @Test func exceptionsNobodyHasAnsweredGetTheAnswerOfTheSeries() async throws {
        var other = exception(2, .needsAction)
        other.attendees.append(EventAttendee(email: "bob@example.com"))
        let app = try await App(server([series(), other, exception(3, .accepted)]))
        let undo = try await app.engine.respond(to: try await app.grid()[0], .declined, wholeSeries: true)
        #expect(try await app.synced() == [.declined, .declined, .declined, .accepted, .declined])
        try await app.engine.undo(undo)
        #expect(try await app.synced() == [.needsAction, .needsAction, .needsAction, .accepted, .needsAction])
    }

    @Test func anInvitationToOneOccurrenceOfAForeignSeries() async throws {
        let app = try await App(server([exception(2, .needsAction)]))
        try await app.engine.respond(to: try await app.grid()[0], .accepted, wholeSeries: true)
        #expect(try await app.synced() == [.accepted])
    }

    @Test func refusals() async throws {
        var own = event(); own.attendees = [EventAttendee(email: "ann@example.com")]
        let app = try await App(server([own]))
        let found = try await app.grid()[0]
        await #expect(throws: CalendarEditError.notInvited) { try await app.engine.respond(to: found, .accepted) }
        #expect(try await !app.store.hasCalendarWrites(account: app.account))
        await app.backend.setCalendars([RemoteCalendar(id: Self.main, name: "Main", isPrimary: true)])
        await app.engine.refresh()
        await #expect(throws: CalendarEditError.readOnlyCalendar) { try await app.engine.respond(to: found, .accepted) }

        let refusing = try await App(server([event()]))
        await refusing.backend.failWrites(with: BackendError.server(status: 403, message: "no"))
        let undo = try await refusing.engine.respond(to: try await refusing.grid()[0], .accepted)
        await refusing.engine.refresh()
        #expect(try await refusing.answers() == [.needsAction])
        #expect(refusing.engine.status.lastWriteFailure?.edits == [undo.id])
        #expect(refusing.engine.status.lastWriteFailure?.kind == .respond)
    }

    @Test func theDemoInvitationCanBeAnswered() async throws {
        let app = try await App(.demo(owner: owner))
        let window = DateInterval(start: Date().addingTimeInterval(-8 * 86_400), duration: 16 * 86_400)
        func pricing() async throws -> EventOccurrence? { try await app.store.occurrences(in: window, zone: .current).fetch().first { $0.title == "Pricing sync" } }
        try await app.engine.respond(to: try #require(try await pricing()), .accepted)
        await app.engine.refresh()
        #expect(try await pricing()?.myResponse == .accepted && app.engine.status.lastWriteFailure == nil)
    }

    @Test func theDemoMailboxHasALetterAboutTheDemoInvitation() throws {
        let data = FakeDataset.sample(), attachment = try #require(data.messages.flatMap(\.attachments).first { $0.filename == "invite.ics" })
        let sent = try #require(ICalendar(parsing: String(decoding: attachment.data, as: UTF8.self)))
        #expect(sent.method == .request && sent.events.count == 1 && sent.events[0].iCalUID == "pricing@calendar.example")
        #expect(sent.events[0].title == "Pricing sync" && sent.events[0].attendees.map(\.response) == [.needsAction, .accepted])
    }

    // MARK: - From a message

    private func mail(_ sequence: Int = 0, type: String = "text/calendar; method=REQUEST") async throws -> (Harness, MessageID) {
        let date: String = at(0).formatted(.iso8601)
        let stamp = date.filter { !"-:".contains($0) }
        let ics = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:e@calendar.example\r\nSEQUENCE:\(sequence)\r\nDTSTART:\(stamp)\r\nSUMMARY:E\r\n"
            + "ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:me@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let harness = try await Harness(.labels, data: dataset(extra: [
            FakeMessage(key: 70, from: ann, to: [owner], subject: "Invitation: E", text: "Join", attachments: [FakeAttachment(filename: "invite.ics", mimeType: type, data: Data(ics.utf8))],
                        date: Date(timeIntervalSince1970: 1_700_200_000)),
        ]))
        try await harness.engine.refresh()
        return (harness, try await harness.row("Invitation: E").id)
    }

    @Test(arguments: ["text/calendar; method=REQUEST", "application/ics"]) func theEventOfAMessageIsFetchedAndAnswered(type: String) async throws {
        let (h, message) = try await mail(type: type)
        #expect(try await h.store.invitation(of: message).fetch() == nil)
        try await h.engine.loadBody(message)
        #expect(try await h.list().filter(\.hasInvitation).map(\.id) == [message])
        #expect(try await h.store.invitation(of: message).fetch()?.standing == .notInCalendar)

        // The calendar has never been synchronized.
        let app = try await App(server([series(), exception(2, .declined)]), store: h.store, account: h.account, sync: false)
        #expect(try await app.engine.fetchInvitedEvent(of: message))
        #expect(await app.backend.lookups == 1)
        #expect(await app.backend.changeRequests == 0)
        let found = try #require(try await h.store.invitation(of: message, zone: .gmt).fetch())
        #expect(found.standing == .current && found.canAnswer && found.occurrence?.start == at(0))
        #expect(try await app.engine.fetchInvitedEvent(of: message))
        #expect(await app.backend.lookups == 1, "nothing to ask for")

        try await app.engine.respond(to: try #require(found.occurrence), .accepted, wholeSeries: true)
        #expect(try await h.store.invitation(of: message).fetch()?.myResponse == .accepted)
        #expect(try await app.synced() == [.accepted, .accepted, .declined, .accepted, .accepted])
    }

    @Test func anOlderEventIsFetchedAndAMissingOneReported() async throws {
        let (h, message) = try await mail(2)
        let app = try await App(server([event()]), store: h.store, account: h.account)
        #expect(try await !app.engine.fetchInvitedEvent(of: message), "the body is not loaded")
        try await h.engine.loadBody(message)
        #expect(try await h.store.invitation(of: message).fetch()?.standing == .calendarIsBehind)
        var newer = event(); newer.sequence = 2; newer.title = "New"
        await app.backend.put(newer, in: Self.main)
        #expect(try await app.engine.fetchInvitedEvent(of: message))
        #expect(try await h.store.invitation(of: message).fetch()?.standing == .current)
        #expect(try await app.grid().map(\.title) == ["New"])

        // Deleted: neither calendar has it.
        await app.backend.remove(.init("e"), from: Self.main)
        await app.engine.refresh()
        let before = await app.backend.lookups
        #expect(try await !app.engine.fetchInvitedEvent(of: message))
        #expect(await app.backend.lookups == before + 2)
        await app.backend.fail(with: BackendError.offline)
        await #expect(throws: BackendError.offline) { try await app.engine.fetchInvitedEvent(of: message) }
        await app.backend.fail(with: nil)
        await app.engine.refresh()
        #expect(app.engine.status.problem == nil)
    }

    /// An answer that is not sent yet is not lost when the server's version arrives.
    @Test func fetchingKeepsAnUnsentAnswer() async throws {
        let (h, message) = try await mail(1)
        try await h.engine.loadBody(message)
        let app = try await App(server([event()]), store: h.store, account: h.account)
        await app.backend.failWrites(with: BackendError.server(status: 503, message: ""))
        try await app.engine.respond(to: try await app.grid()[0], .accepted)
        var newer = event(); newer.sequence = 1; newer.title = "New"
        await app.backend.put(newer, in: Self.main)
        #expect(try await app.engine.fetchInvitedEvent(of: message))
        #expect(try await app.grid().map(\.title) == ["New"])
        #expect(try await app.answers() == [.accepted])
        await app.backend.failWrites(with: nil)
        #expect(try await app.synced() == [.accepted])
    }

    @Test func messagesLoadedBeforeTheUpgradeAreLookedThrough() async throws {
        let (h, message) = try await mail()
        try await h.engine.loadBody(message)
        try await h.engine.loadBody(try await h.row("Message 1").id)
        try await h.store.write { db in
            try db.execute(sql: "UPDATE message SET has_invitation = NULL; DELETE FROM invitation")
        }
        #expect(try await !h.row("Invitation: E").hasInvitation)
        let engine = try await SyncEngine(store: h.store, account: h.account, backend: h.backend, configuration: {
            var configuration = Harness.configuration()
            configuration.prefetchCount = 1
            return configuration
        }())
        try await engine.start()
        try await eventually { try await h.row("Invitation: E").hasInvitation }
        try await eventually { try await h.store.unexaminedBodies(account: h.account, limit: 10).isEmpty }
        #expect(try await h.store.invitation(of: message).fetch() != nil)
        await engine.stop()
    }
}
