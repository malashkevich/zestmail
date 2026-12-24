import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

/// Edits through the engine, checked on the grid. Every change is looked at three times: at once, after it has been
/// sent, and in a second app that has only seen the server.
struct CalendarEditTests {
    private static let zone = TimeZone(identifier: "Europe/Berlin")!
    private var zone: TimeZone { Self.zone }
    private static let main = RemoteCalendarID("main"), readOnly = RemoteCalendarID("holidays"), team = RemoteCalendarID("team")

    private static func at(_ day: Int, _ hour: Int, minutes: Int = 60) -> EventTime {
        let start = CalendarDay(year: 2026, month: 12, day: day).start(in: zone).addingTimeInterval(TimeInterval(hour * 3600))
        return .timed(start: start, end: start.addingTimeInterval(TimeInterval(minutes * 60)), timeZone: zone.identifier)
    }
    private func at(_ day: Int, _ hour: Int, minutes: Int = 60) -> EventTime { Self.at(day, hour, minutes: minutes) }

    private struct App {
        let store: Store, backend: FakeCalendarBackend, engine: CalendarEngine, account: AccountID

        init(_ backend: FakeCalendarBackend) async throws {
            store = try Store.inMemory()
            account = try await store.openAccount(kind: "test", email: "me@example.com")
            self.backend = backend
            let now = CalendarDay(year: 2026, month: 12, day: 23).start(in: CalendarEditTests.zone)
            engine = CalendarEngine(store: store, account: account, backend: backend, now: { now })
            await engine.refresh()
        }

        func occurrences() async throws -> [EventOccurrence] {
            let window = DateInterval(start: CalendarDay(year: 2026, month: 12, day: 21).start(in: CalendarEditTests.zone),
                                      end: CalendarDay(year: 2026, month: 12, day: 28).start(in: CalendarEditTests.zone))
            return try await store.occurrences(in: window, zone: CalendarEditTests.zone).fetch()
        }

        /// "Title 22@10+60": the day, the hour and the length in minutes.
        func grid() async throws -> [String] {
            try await occurrences().map { event in
                let day = CalendarDay(event.start, in: CalendarEditTests.zone)
                let hour = Int(event.start.timeIntervalSince(day.start(in: CalendarEditTests.zone)) / 3600)
                return "\(event.title) \(day.day)" + (event.isAllDay ? "" : "@\(hour)+\(Int(event.end.timeIntervalSince(event.start) / 60))")
            }
        }

        func find(_ title: String, _ day: Int) async throws -> EventOccurrence {
            try #require(try await occurrences().first { $0.title == title && CalendarDay($0.start, in: CalendarEditTests.zone).day == day })
        }

        func calendar(_ name: String = "Main") async throws -> CalendarID {
            try #require(try await store.calendars().fetch().first { $0.name == name }).id
        }
    }

    private func make(_ events: [RemoteEvent] = []) async throws -> App {
        try await App(FakeCalendarBackend(calendars: [
            RemoteCalendar(id: Self.main, name: "Main", isPrimary: true, canEdit: true),
            RemoteCalendar(id: Self.readOnly, name: "Holidays"),
            RemoteCalendar(id: Self.team, name: "Team", canEdit: true),
        ], events: [Self.main: events, Self.readOnly: [RemoteEvent(id: .init("h"), title: "Holiday", time: at(27, 1))]]))
    }

    private func single() -> RemoteEvent {
        RemoteEvent(id: .init("a"), title: "A", location: "Room", time: at(22, 10),
                    attendees: [EventAttendee(email: "ann@example.com", name: "Ann", response: .accepted)])
    }
    /// Every day from the 14th at 9.
    private func series(_ rule: String = "RRULE:FREQ=DAILY") -> RemoteEvent {
        RemoteEvent(id: .init("s"), title: "S", time: at(14, 9), recurrence: [rule])
    }
    private func seriesWithExceptions() -> [RemoteEvent] {
        [series(), RemoteEvent(id: .init("s-24"), title: "S late", time: at(24, 15), masterID: .init("s"), originalStart: at(24, 9).key),
         RemoteEvent(id: .init("s-25"), time: at(25, 9), masterID: .init("s"), originalStart: at(25, 9).key, status: .cancelled)]
    }

    private func expect(_ app: App, _ grid: [String], _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let grid = grid + ["Holiday 27@1+60"]
        let sorted = grid.sorted()
        #expect(try await app.grid().sorted() == sorted, "at once", sourceLocation: sourceLocation)
        await app.engine.refresh()
        #expect(try await app.grid().sorted() == sorted, "after sending", sourceLocation: sourceLocation)
        #expect(try await !app.store.hasCalendarWrites(account: app.account), sourceLocation: sourceLocation)
        #expect(app.engine.status.lastWriteFailure == nil && app.engine.status.problem == nil, sourceLocation: sourceLocation)
        #expect(try await App(app.backend).grid().sorted() == sorted, "elsewhere", sourceLocation: sourceLocation)
    }

    private let daily = (21...27).map { "S \($0)@9+60" }

    // MARK: - Single events

    @Test func createEditMoveDelete() async throws {
        let app = try await make()
        let created = try await app.engine.create(EventDraft(
            title: "Plan", location: "Room", notes: "Notes", time: at(22, 10), attendees: [EventAttendee(email: " ann@example.com "), EventAttendee(email: "ANN@example.com")],
            addsConference: true, isTransparent: true), in: try await app.calendar(), notify: .all)
        try await expect(app, ["Plan 22@10+60"])
        let id = try #require(created.event)
        var details = try #require(try await app.store.eventDetails(id).fetch())
        #expect(details.location == "Room" && details.notes == "Notes" && details.isTransparent && details.attendees.map(\.email) == ["ann@example.com"])
        #expect(details.conferenceURL?.hasPrefix("https://meet.example/") == true)
        #expect(await app.backend.writes.map(\.notify) == [.all])

        try await app.engine.update(try await app.find("Plan", 22), EventPatch(time: at(23, 11, minutes: 30)))
        try await expect(app, ["Plan 23@11+30"])
        try await app.engine.update(try await app.find("Plan", 23), EventPatch(title: "Plan B", location: "", conference: .remove))
        try await expect(app, ["Plan B 23@11+30"])
        details = try #require(try await app.store.eventDetails(id).fetch())
        #expect(details.location == nil && details.notes == "Notes" && details.conferenceURL == nil)

        let day = CalendarDay(year: 2026, month: 12, day: 24)
        try await app.engine.update(try await app.find("Plan B", 23), EventPatch(time: .allDay(start: day, end: day.adding(days: 1))))
        try await expect(app, ["Plan B 24"])
        try await app.engine.delete(try await app.find("Plan B", 24))
        try await expect(app, [])
    }

    @Test func guestsWhoStayKeepTheirAnswers() async throws {
        let app = try await make([single()])
        try await app.engine.update(try await app.find("A", 22), EventPatch(attendees: [EventAttendee(email: "Ann@example.com", isOptional: true), EventAttendee(email: "bob@example.com")]))
        await app.engine.refresh()
        let guests = try #require(await app.backend.events(in: Self.main).first).attendees
        #expect(guests == [EventAttendee(email: "ann@example.com", name: "Ann", response: .accepted, isOptional: true), EventAttendee(email: "bob@example.com")])
    }

    @Test func impossibleEditsAreRefusedBeforeAnythingChanges() async throws {
        let app = try await make([single()])
        let event = try await app.find("A", 22), holiday = try await app.find("Holiday", 27), holidays = try await app.calendar("Holidays")
        await #expect(throws: CalendarEditError.readOnlyCalendar) { try await app.engine.create(EventDraft(time: at(22, 1)), in: holidays) }
        await #expect(throws: CalendarEditError.readOnlyCalendar) { try await app.engine.update(holiday, EventPatch(title: "X")) }
        await #expect(throws: CalendarEditError.readOnlyCalendar) { try await app.engine.delete(holiday) }
        await #expect(throws: CalendarEditError.invalidTime) {
            guard case let .timed(start, end, zone) = event.time else { return }
            try await app.engine.update(event, EventPatch(time: .timed(start: end, end: start, timeZone: zone)))
        }
        await #expect(throws: CalendarEditError.invalidGuest("nobody")) { try await app.engine.update(event, EventPatch(attendees: [EventAttendee(email: "nobody")])) }
        #expect(try await !app.store.hasCalendarWrites(account: app.account))
        try await app.engine.delete(event)
        await #expect(throws: CalendarEditError.eventNotFound) { try await app.engine.delete(event) }
        try await expect(app, [])
    }

    // MARK: - Series

    @Test func oneOccurrence() async throws {
        let app = try await make([series()])
        let tuesday = try await app.find("S", 22)
        try await app.engine.update(tuesday, EventPatch(title: "Moved", time: at(22, 14)))
        try await app.engine.delete(try await app.find("S", 23))
        let rest = daily.filter { $0 != "S 22@9+60" && $0 != "S 23@9+60" }
        let row = try await app.find("Moved", 22).event
        try await expect(app, rest + ["Moved 22@14+60"])
        #expect(try await app.find("Moved", 22).event == row, "the row survives getting the server's id")
        // The occurrence as it was before it became an exception still names it.
        try await app.engine.update(tuesday, EventPatch(title: "Again"))
        try await expect(app, rest + ["Again 22@14+60"])
        #expect(await app.backend.events(in: Self.main).count == 3)
    }

    @Test func allOccurrences() async throws {
        let app = try await make([series("RRULE:FREQ=DAILY;UNTIL=20261226T080000Z")])
        try await app.engine.update(try await app.find("S", 23), EventPatch(title: "T", time: at(23, 11, minutes: 30)), scope: .all)
        try await expect(app, (21...26).map { "T \($0)@11+30" })
        #expect(await app.backend.events(in: Self.main).first?.time == at(14, 11, minutes: 30))
        try await app.engine.delete(try await app.find("T", 23), scope: .all)
        try await expect(app, [])
    }

    @Test func movingAllToAnotherDay() async throws {
        let app = try await make([series("RRULE:FREQ=WEEKLY;BYDAY=MO")])
        try await app.engine.update(try await app.find("S", 21), EventPatch(time: at(23, 10)), scope: .all)
        try await expect(app, ["S 23@10+60"])
        #expect(await app.backend.events(in: Self.main).first?.time == at(16, 10))
    }

    @Test func aMovedSeriesStillSkipsWhatWasDeleted() async throws {
        let app = try await make(seriesWithExceptions())
        // Only the length: exceptions stay as they are.
        try await app.engine.update(try await app.find("S", 21), EventPatch(time: at(21, 9, minutes: 30)), scope: .all)
        try await expect(app, ["S 21@9+30", "S 22@9+30", "S 23@9+30", "S late 24@15+60", "S 26@9+30", "S 27@9+30"])
        try await app.engine.update(try await app.find("S", 21), EventPatch(time: at(21, 10)), scope: .all)
        try await expect(app, [21, 22, 23, 24, 26, 27].map { "S \($0)@10+60" })
    }

    @Test func thisAndFollowing() async throws {
        let app = try await make([series("RRULE:FREQ=DAILY;COUNT=12")] + seriesWithExceptions().dropFirst())
        // Twelve from the 14th: the last is the 25th, and that one is cancelled.
        let edit = try await app.engine.update(try await app.find("S", 23), EventPatch(title: "N", time: at(23, 12)), scope: .following)
        try await expect(app, ["S 21@9+60", "S 22@9+60", "N 23@12+60", "N 24@12+60"])
        #expect(try await app.find("N", 23).event == edit.event)
        try await app.engine.delete(try await app.find("N", 24), scope: .following)
        try await expect(app, ["S 21@9+60", "S 22@9+60", "N 23@12+60"])
    }

    @Test func followingFromTheFirstOccurrenceIsTheWholeSeries() async throws {
        var event = series(); event.time = at(22, 9)
        let app = try await make([event])
        try await app.engine.update(try await app.find("S", 22), EventPatch(title: "T"), scope: .following)
        #expect(await app.backend.events(in: Self.main).count == 1)
        try await expect(app, (22...27).map { "T \($0)@9+60" })
        try await app.engine.delete(try await app.find("T", 22), scope: .following)
        try await expect(app, [])
    }

    @Test func anEventCanStartRepeating() async throws {
        let app = try await make([single()])
        try await app.engine.update(try await app.find("A", 22), EventPatch(recurrence: ["RRULE:FREQ=DAILY;COUNT=2"]))
        try await expect(app, ["A 22@10+60", "A 23@10+60"])
        try await app.engine.update(try await app.find("A", 23), EventPatch(recurrence: []), scope: .all)
        try await expect(app, ["A 22@10+60"])
    }

    // MARK: - Undo

    @Test(arguments: [false, true]) func undo(afterSending: Bool) async throws {
        let app = try await make([single()] + seriesWithExceptions())
        let before = try await app.grid().filter { $0 != "Holiday 27@1+60" }
        let calendar = try await app.calendar()
        let edits: [(String, () async throws -> CalendarUndo)] = [
            ("create", { try await app.engine.create(EventDraft(title: "New", time: at(21, 1)), in: calendar) }),
            ("move", { try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B", time: at(25, 1))) }),
            ("delete", { try await app.engine.delete(try await app.find("A", 22)) }),
            ("move this", { try await app.engine.update(try await app.find("S", 22), EventPatch(time: at(22, 20))) }),
            ("delete this", { try await app.engine.delete(try await app.find("S", 23)) }),
            ("delete an exception", { try await app.engine.delete(try await app.find("S late", 24)) }),
            ("move all", { try await app.engine.update(try await app.find("S", 22), EventPatch(time: at(22, 20)), scope: .all) }),
            ("delete all", { try await app.engine.delete(try await app.find("S", 22), scope: .all) }),
            ("change following", { try await app.engine.update(try await app.find("S", 22), EventPatch(title: "F"), scope: .following) }),
            ("delete following", { try await app.engine.delete(try await app.find("S", 22), scope: .following) }),
        ]
        for (name, edit) in edits {
            let token = try await edit()
            #expect(try await app.grid().filter { $0 != "Holiday 27@1+60" } != before, "\(name)")
            if afterSending { await app.engine.refresh() }
            try await app.engine.undo(token)
            // The second time does nothing.
            try await app.engine.undo(token)
            if !afterSending { #expect(try await !app.store.hasCalendarWrites(account: app.account), "\(name)") }
            try await expect(app, before)
        }
    }

    @Test func undoOfADeletionRestoresTheEventItself() async throws {
        var event = single(); event.conferenceURL = "https://meet.example/a"; event.providerData = #"{"visibility":"private"}"#
        var invitation = single(); invitation.id = .init("b"); invitation.title = "B"; invitation.organizer = EmailAddress(email: "ann@example.com")
        invitation.providerData = "{}"
        event.iCalUID = "a@example.com"; event.sequence = 1
        invitation.iCalUID = "b@example.com"; invitation.sequence = 2
        event.reminders = .custom([15]); invitation.reminders = .off
        let app = try await make([event, invitation])
        for title in ["A", "B"] {
            let token = try await app.engine.delete(try await app.find(title, 22))
            await app.engine.refresh()
            try await app.engine.undo(token)
            try await expect(app, ["A 22@10+60", "B 22@10+60"])
        }
        // Under the same id and with the same video call.
        #expect(await app.backend.events(in: Self.main) == [event, invitation])
    }

    @Test func anEventTheServerForgotIsCopiedOnlyByItsOrganizer() async throws {
        var event = single(); event.conferenceURL = "https://meet.example/a"; event.providerData = #"{"visibility":"private"}"#
        var invitation = single(); invitation.id = .init("b"); invitation.title = "B"; invitation.organizer = EmailAddress(email: "ann@example.com")
        let app = try await make([event, invitation] + seriesWithExceptions())
        await app.backend.forgetDeleted()
        let before = try await app.grid().filter { !$0.hasPrefix("Holiday") }

        let moved = try await app.engine.update(try await app.find("A", 22), EventPatch(time: at(22, 11)))
        let deleted = try await app.engine.delete(try await app.find("A", 22))
        await app.engine.refresh()
        try await app.engine.undo(deleted)
        await app.engine.refresh()
        let copy = try #require(await app.backend.events(in: Self.main).first { $0.title == "A" })
        #expect(copy.id != event.id && copy.providerData == event.providerData && copy.conferenceURL != nil && copy.attendees == event.attendees)
        // The edit before the deletion can still be undone, although the event has another id now.
        try await app.engine.undo(moved)
        try await expect(app, before)

        let series = try await app.engine.delete(try await app.find("S", 22), scope: .all)
        await app.engine.refresh()
        try await app.engine.undo(series)
        try await expect(app, before)

        let token = try await app.engine.delete(try await app.find("B", 22))
        await app.engine.refresh()
        try await app.engine.undo(token)
        await app.engine.refresh()
        #expect(app.engine.status.lastWriteFailure?.kind == .undo)
        #expect(try await app.grid().contains { $0.hasPrefix("B ") } == false)
    }

    @Test func aSplitKeepsWhatTheAppDoesNotShowAndLaterExceptions() async throws {
        var events = seriesWithExceptions()
        events[0].providerData = #"{"visibility":"private"}"#; events[1].providerData = #"{"colorId":"5","visibility":"private"}"#
        let app = try await make(events)
        let edit = try await app.engine.update(try await app.find("S", 22), EventPatch(title: "N"), scope: .following)
        let after = ["S 21@9+60", "N 22@9+60", "N 23@9+60", "S late 24@15+60", "N 26@9+60", "N 27@9+60"]
        try await expect(app, after)
        let saved = await app.backend.events(in: Self.main)
        #expect(saved.first { $0.title == "N" && $0.masterID == nil }?.providerData == events[0].providerData)
        #expect(saved.first { $0.title == "S late" }?.providerData == events[1].providerData)
        try await app.engine.undo(edit)
        try await expect(app, ["S 21@9+60", "S 22@9+60", "S 23@9+60", "S late 24@15+60", "S 26@9+60", "S 27@9+60"])
    }

    @Test func editingAllFromAnExceptionChangesItToo() async throws {
        let app = try await make(seriesWithExceptions())
        try await app.engine.update(try await app.find("S late", 24), EventPatch(title: "T"), scope: .all)
        try await expect(app, ["T 21@9+60", "T 22@9+60", "T 23@9+60", "T 24@15+60", "T 26@9+60", "T 27@9+60"])
    }

    @Test func anEventWithUnknownPropertiesIsNotCopied() async throws {
        let store = try Store.inMemory()
        let account = try await store.openAccount(kind: "test", email: "me@example.com")
        try await store.saveCalendars([RemoteCalendar(id: Self.main, name: "Main", canEdit: true)], account: account)
        let calendar = try await store.calendars().fetch()[0].id
        try await store.apply(CalendarChanges(upserts: [series()], nextCursor: SyncCursor(rawValue: Data())), to: calendar, replacing: true)
        let window = DateInterval(start: try #require(at(22, 0).start), duration: 86_400)
        let event = try #require(try await store.occurrences(in: window, zone: zone).fetch().first)
        let engine = CalendarEngine(store: store, account: account, backend: FakeCalendarBackend())
        await #expect(throws: CalendarEditError.notLoadedYet) { try await engine.update(event, EventPatch(title: "N"), scope: .following) }
        try await engine.update(event, EventPatch(title: "N"), scope: .this)
    }

    // MARK: - Another calendar

    @Test(arguments: [false, true]) func movingWithinAnAccount(afterSending: Bool) async throws {
        let app = try await make([single()] + seriesWithExceptions())
        let team = try await app.calendar("Team"), main = try await app.calendar()
        let grid = try await app.grid().filter { !$0.hasPrefix("Holiday") }
        for title in ["A", "S"] {
            let token = try await app.engine.move(try await app.find(title, 22), to: team)
            #expect(try await app.find(title, 22).calendar == team)
            #expect(try await app.find(title, 22).event == token.event)
            if afterSending {
                try await expect(app, grid)
                #expect(try await app.find(title, 22).calendar == team)
                #expect(await app.backend.events(in: Self.team).count == (title == "A" ? 1 : 3))
                // An edit in the new calendar, sent together with the way back.
                let edit = try await app.engine.update(try await app.find(title, 22), EventPatch(title: "X"))
                try await app.engine.undo(edit)
            }
            try await app.engine.undo(token)
            #expect(try await app.find(title, 22).calendar == main)
            if !afterSending { #expect(try await !app.store.hasCalendarWrites(account: app.account)) }
            try await expect(app, grid)
            #expect(await app.backend.events(in: Self.team).isEmpty)
        }
    }

    @Test func aRefusedMovePutsTheEventBackWithItsLaterEdits() async throws {
        let app = try await make([single()])
        await app.backend.failWrites(with: BackendError.server(status: 403, message: ""))
        let move = try await app.engine.move(try await app.find("A", 22), to: try await app.calendar("Team"))
        let edit = try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        await app.engine.refresh()
        let failure = try #require(app.engine.status.lastWriteFailure)
        #expect(failure.kind == .move && failure.eventTitle == "A" && failure.edits == [move.id, edit.id])
        #expect(try await app.find("A", 22).calendar == app.calendar())
        #expect(try await !app.store.hasCalendarWrites(account: app.account))
    }

    @Test func impossibleMovesAreRefused() async throws {
        var invitation = single(); invitation.organizer = EmailAddress(email: "ann@example.com")
        let app = try await make([invitation, series()])
        let main = try await app.calendar(), holidays = try await app.calendar("Holidays"), team = try await app.calendar("Team")
        let event = try await app.find("A", 22), own = try await app.find("S", 22), holiday = try await app.find("Holiday", 27)
        await #expect(throws: CalendarEditError.readOnlyCalendar) { try await app.engine.move(own, to: holidays) }
        await #expect(throws: CalendarEditError.readOnlyCalendar) { try await app.engine.move(holiday, to: main) }
        await #expect(throws: CalendarEditError.notOrganizer) { try await app.engine.move(event, to: team) }
        try await app.engine.undo(try await app.engine.move(own, to: main))
        #expect(try await !app.store.hasCalendarWrites(account: app.account))
    }

    private func second(_ app: App) async throws -> (engine: CalendarEngine, backend: FakeCalendarBackend, calendar: CalendarID, account: AccountID) {
        let backend = FakeCalendarBackend(calendars: [RemoteCalendar(id: .init("other"), name: "Other", canEdit: true)])
        let account = try await app.store.openAccount(kind: "test", email: "other@example.com")
        let engine = CalendarEngine(store: app.store, account: account, backend: backend, now: { CalendarDay(year: 2026, month: 12, day: 23).start(in: Self.zone) })
        await engine.refresh()
        return (engine, backend, try await app.calendar("Other"), account)
    }

    @Test(arguments: [false, true]) func movingToAnotherAccount(afterSending: Bool) async throws {
        var events = seriesWithExceptions()
        events[0].attendees = [EventAttendee(email: "me@example.com", response: .accepted, isSelf: true), EventAttendee(email: "ann@example.com", response: .accepted)]
        events[0].providerData = #"{"visibility":"private"}"#
        let app = try await make(events), other = try await second(app)
        let grid = try await app.grid()
        let token = try await app.engine.move(try await app.find("S", 22), to: other.calendar)
        #expect(try await app.grid() == grid)
        #expect(try await app.find("S", 22).calendar == other.calendar)
        #expect(try await app.find("S", 22).event == token.event)
        if afterSending {
            // Nothing is deleted before the copy exists.
            await app.engine.refresh()
            #expect(await app.backend.writes.isEmpty)
            await other.engine.refresh(); await app.engine.refresh()
            #expect(await app.backend.events(in: Self.main).isEmpty)
            let copy = try #require(await other.backend.events(in: .init("other")).first { $0.masterID == nil })
            #expect(copy.providerData == events[0].providerData && copy.organizer?.email == "other@example.com")
            #expect(copy.attendees.map(\.email) == ["ann@example.com"])
            #expect(try await app.grid() == grid)
        }
        try await app.engine.undo(token)
        #expect(try await app.grid() == grid)
        for _ in 0..<2 { await app.engine.refresh(); await other.engine.refresh() }
        #expect(try await app.grid() == grid)
        #expect(try await app.find("S", 22).calendar == app.calendar())
        #expect(await other.backend.events(in: .init("other")).isEmpty)
        #expect(await app.backend.events(in: Self.main).count == 3)
        #expect(try await !app.store.hasCalendarWrites(account: app.account))
        #expect(try await !app.store.hasCalendarWrites(account: other.account))
    }

    @Test func aMoveToAnotherAccountThatFailsLeavesTheEventWhereItWas() async throws {
        let app = try await make([single()]), other = try await second(app)
        // Refused by the new account.
        await other.backend.failWrites(with: BackendError.server(status: 403, message: ""))
        let first = try await app.engine.move(try await app.find("A", 22), to: other.calendar)
        await other.engine.refresh()
        #expect(other.engine.status.lastWriteFailure?.edits == [first.id])
        #expect(try await app.find("A", 22).calendar == app.calendar())
        try await app.engine.undo(first)
        #expect(try await !app.store.hasCalendarWrites(account: app.account))
        // Copied, but the old one cannot be deleted: the copy goes.
        await other.backend.failWrites(with: nil)
        await app.backend.failWrites(with: BackendError.server(status: 403, message: ""))
        try await app.engine.move(try await app.find("A", 22), to: other.calendar)
        await other.engine.refresh(); await app.engine.refresh(); await other.engine.refresh()
        #expect(app.engine.status.lastWriteFailure?.kind == .move)
        #expect(await other.backend.events(in: .init("other")).isEmpty)
        #expect(try await app.grid() == ["A 22@10+60", "Holiday 27@1+60"])
        await app.engine.clearWriteFailure()
        // The new account is removed before the copy was made: the original must not be deleted.
        await app.backend.failWrites(with: nil)
        try await app.engine.move(try await app.find("A", 22), to: other.calendar)
        try await app.store.removeAccount(other.account)
        try await expect(app, ["A 22@10+60"])
    }

    @Test func startedEnginesMoveBetweenAccountsByThemselves() async throws {
        let app = try await make([single()]), other = try await second(app)
        await app.engine.start(); await other.engine.start()
        try await app.engine.move(try await app.find("A", 22), to: other.calendar)
        for _ in 0..<500 where try await app.store.hasCalendarWrites(account: app.account) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await app.backend.events(in: Self.main).isEmpty)
        #expect(await other.backend.events(in: .init("other")).map(\.title) == ["A"])
        await app.engine.stop(); await other.engine.stop()
    }

    // MARK: - Joining

    private func hours(_ app: App, _ title: String, _ hours: [Int]) async throws -> [CalendarUndo] {
        var tokens: [CalendarUndo] = []
        for hour in hours { tokens.append(try await app.engine.update(try await app.find(title, 22), EventPatch(time: at(22, hour)))) }
        return tokens
    }

    @Test(arguments: [false, true]) func editsInARowAreOneRequest(afterAnAttempt: Bool) async throws {
        let app = try await make([single(), series()])
        await app.backend.fail(with: BackendError.offline)
        var tokens = try await hours(app, "A", [11])
        // Even if the first one may have got through: a patch can be repeated.
        if afterAnAttempt { await app.engine.refresh() }
        tokens += try await hours(app, "A", [12, 13, 14])
        try await app.engine.update(try await app.find("S", 22), EventPatch(title: "T"))
        tokens.append(try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B")))
        await app.backend.fail(with: nil)
        try await expect(app, ["B 22@14+60", "T 22@9+60"] + daily.filter { $0 != "S 22@9+60" })
        let writes = await app.backend.writes
        #expect(writes.count == 2 && writes.first?.action == .patch(.event(.init("a")), EventPatch(title: "B", time: at(22, 14))))
        // Each one can still be undone separately, and those undos are joined too.
        for (token, expected) in zip(tokens.reversed(), ["A 22@14+60", "A 22@13+60", "A 22@12+60", "A 22@11+60", "A 22@10+60"]) {
            try await app.engine.undo(token)
            #expect(try await app.grid().contains(expected))
        }
        await app.engine.refresh()
        #expect(await app.backend.writes.count == 3)
        #expect(try await app.find("A", 22).time == at(22, 10))
    }

    @Test func undoBeforeSendingTakesBackOneEditOfSeveral() async throws {
        let app = try await make([single()])
        let tokens = try await hours(app, "A", [11, 12])
        try await app.engine.undo(tokens[1])
        try await expect(app, ["A 22@11+60"])
        #expect(await app.backend.writes.count == 1)
        try await app.engine.undo(tokens[0])
        try await expect(app, ["A 22@10+60"])
    }

    @Test func editsOfANewEventAreSentWithIt() async throws {
        let app = try await make()
        let create = try await app.engine.create(EventDraft(title: "New", time: at(22, 8), addsConference: true), in: try await app.calendar())
        _ = try await hours(app, "New", [9, 10])
        let rename = try await app.engine.update(try await app.find("New", 22), EventPatch(title: "New 2"))
        try await expect(app, ["New 2 22@10+60"])
        #expect(await app.backend.writes.count == 1)
        #expect(await app.backend.events(in: Self.main).first?.conferenceURL != nil)
        try await app.engine.undo(rename)
        try await expect(app, ["New 22@10+60"])
        try await app.engine.undo(create)
        try await expect(app, [])
    }

    @Test func anEventCreatedAndDeletedIsNotSent() async throws {
        let app = try await make()
        // The network is certainly gone, so the attempt does not count.
        await app.backend.fail(with: CalendarError.unreachable)
        try await app.engine.create(EventDraft(title: "New", time: at(22, 8)), in: try await app.calendar())
        await app.engine.refresh()
        #expect(app.engine.status.problem == .offline)
        await app.backend.fail(with: nil)
        _ = try await hours(app, "New", [9])
        let delete = try await app.engine.delete(try await app.find("New", 22))
        try await expect(app, [])
        #expect(await app.backend.writes.isEmpty)
        // The server has never seen it, but it can be brought back.
        try await app.engine.undo(delete)
        try await expect(app, ["New 22@9+60"])
    }

    @Test func changesBeforeADeletionAreNotSent() async throws {
        let app = try await make([single()])
        _ = try await hours(app, "A", [11, 12])
        let delete = try await app.engine.delete(try await app.find("A", 22))
        try await expect(app, [])
        #expect(await app.backend.writes.map(\.action) == [.delete(.event(.init("a")))])
        try await app.engine.undo(delete)
        try await expect(app, ["A 22@12+60"])
    }

    @Test func anInsertThatMayHaveGotThroughIsNotChanged() async throws {
        let app = try await make()
        await app.backend.fail(with: BackendError.offline)
        try await app.engine.create(EventDraft(title: "New", time: at(22, 8)), in: try await app.calendar())
        await app.engine.refresh()
        await app.backend.fail(with: nil)
        _ = try await hours(app, "New", [9, 10])
        try await expect(app, ["New 22@10+60"])
        #expect(await app.backend.writes.count == 2)
    }

    @Test func differentNotificationsAreNotJoined() async throws {
        let app = try await make([single()])
        try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        try await app.engine.update(try await app.find("B", 22), EventPatch(title: "C"), notify: .all)
        try await expect(app, ["C 22@10+60"])
        #expect(await app.backend.writes.map(\.notify) == [.none, .all])
    }

    // MARK: - Which edits a failure takes along

    @Test func aFailureNamesTheEditsItInvalidates() async throws {
        let app = try await make([single(), series()])
        let good = try await app.engine.update(try await app.find("S", 22), EventPatch(title: "T"))
        await app.engine.refresh()
        await app.backend.failWrites(with: BackendError.server(status: 403, message: ""))
        let joined = try await hours(app, "A", [11, 12])
        await app.engine.refresh()
        #expect(app.engine.status.lastWriteFailure?.edits == Set(joined.map(\.id)))
        // Until the message is dismissed the list grows, so that a slow observer misses nothing.
        let next = try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        await app.engine.refresh()
        #expect(app.engine.status.lastWriteFailure?.edits == Set(joined.map(\.id) + [next.id]))
        await app.engine.clearWriteFailure()
        // An edit of an event that was never created goes with it; one of another event does not.
        let create = try await app.engine.create(EventDraft(title: "New", time: at(23, 8)), in: try await app.calendar())
        let edit = try await app.engine.update(try await app.find("New", 23), EventPatch(title: "X"), notify: .all)
        await app.engine.refresh()
        #expect(app.engine.status.lastWriteFailure?.edits == [create.id, edit.id])
        await app.engine.clearWriteFailure()
        await app.backend.failWrites(with: nil)
        try await app.engine.undo(good)
        try await expect(app, ["A 22@10+60"] + daily)
    }

    @Test func aBadEditDoesNotTakeItsNeighboursAlong() async throws {
        let app = try await make([single()])
        let first = try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        let bad = try await app.engine.update(try await app.find("B", 22), EventPatch(recurrence: ["RRULE:FREQ=NONSENSE"]))
        let last = try await app.engine.update(try await app.find("B", 22), EventPatch(location: "Hall"), scope: .all)
        await app.backend.failWrites(with: BackendError.server(status: 400, message: "Invalid recurrence")) { write in
            if case let .patch(_, patch) = write.action { patch.recurrence != nil } else { false }
        }
        await app.engine.refresh()
        #expect(app.engine.status.lastWriteFailure?.edits == [bad.id])
        #expect(await app.backend.events(in: Self.main).first?.location == "Hall")
        try await app.engine.undo(last)
        try await app.engine.undo(first)
        await app.engine.refresh()
        #expect(try await app.grid() == ["A 22@10+60", "Holiday 27@1+60"])
        #expect(await app.backend.events(in: Self.main).first?.location == "Room")
    }

    // MARK: - Trouble

    @Test func offlineEditsWaitAndAreSentInOrder() async throws {
        let app = try await make([single()])
        await app.backend.fail(with: BackendError.offline)
        try await app.engine.create(EventDraft(title: "New", time: at(23, 8)), in: try await app.calendar())
        try await app.engine.update(try await app.find("New", 23), EventPatch(time: at(24, 8)))
        try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        await app.engine.refresh()
        #expect(app.engine.status.problem == .offline && app.engine.status.lastWriteFailure == nil)
        #expect(try await app.grid() == ["B 22@10+60", "New 24@8+60", "Holiday 27@1+60"])
        // Another engine over the same database, as after a restart.
        await app.backend.fail(with: nil)
        await CalendarEngine(store: app.store, account: app.account, backend: app.backend).refresh()
        #expect(await app.backend.writes.count == 3, "the insert may have got through, so its edit goes separately")
        await app.engine.refresh()
        try await expect(app, ["B 22@10+60", "New 24@8+60"])
    }

    @Test func aRefusedEditIsTakenBackAndTold() async throws {
        let app = try await make([single(), series()])
        let before = try await app.grid()
        let refusals: [any Error] = [BackendError.server(status: 403, message: "Forbidden"), BackendError.notFound, BackendError.server(status: 400, message: "Bad")]
        for error in refusals {
            await app.backend.failWrites(with: error)
            let token = try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
            await app.engine.refresh()
            #expect(try await app.grid() == before)
            let failure = try #require(app.engine.status.lastWriteFailure)
            #expect(failure.kind == .update && failure.eventTitle == "A" && !failure.message.isEmpty)
            #expect(app.engine.status.problem == nil)
            await app.engine.clearWriteFailure()
            #expect(app.engine.status.lastWriteFailure == nil)
            // There is nothing to undo any more.
            try await app.engine.undo(token)
            #expect(try await !app.store.hasCalendarWrites(account: app.account))
        }
        // An event that was not created takes the later edits of it along: one message, not two.
        try await app.engine.create(EventDraft(title: "New", time: at(23, 8)), in: try await app.calendar())
        try await app.engine.update(try await app.find("New", 23), EventPatch(title: "New 2"))
        try await app.engine.delete(try await app.find("S", 22), scope: .following)
        await app.engine.refresh()
        #expect(try await app.grid() == before)
        #expect(try await !app.store.hasCalendarWrites(account: app.account))
    }

    @Test func aSplitThatFailsHalfwayIsPutBack() async throws {
        let app = try await make(seriesWithExceptions())
        let before = try await app.grid()
        _ = try await app.engine.update(try await app.find("S", 22), EventPatch(title: "F"), scope: .following)
        // The exception is cancelled and the series ended; then the new series is refused.
        for _ in 0..<2 {
            let write = try #require(try await app.store.takeCalendarWrite(account: app.account))
            let event = try await app.backend.apply(try #require(write.write), in: write.calendar)
            _ = try await app.store.confirmCalendarWrite(write, event: event)
        }
        let insert = try #require(try await app.store.takeCalendarWrite(account: app.account))
        guard case .insert = insert.write?.action else { Issue.record("not the insert"); return }
        #expect(try await app.store.failCalendarWrite(insert).title == "F")
        try await expect(app, before.filter { $0 != "Holiday 27@1+60" })
    }

    @Test func serverFailuresAreRetriedAFewTimes() async throws {
        let app = try await make([single()])
        await app.backend.failWrites(with: BackendError.server(status: 503, message: ""))
        try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        for _ in 0..<4 {
            await app.engine.refresh()
            #expect(try await app.find("B", 22).title == "B")
            #expect(app.engine.status.lastWriteFailure == nil)
        }
        await app.engine.refresh()
        #expect(try await app.find("A", 22).title == "A")
        #expect(app.engine.status.lastWriteFailure != nil)
    }

    @Test func missingAccessKeepsTheEdit() async throws {
        let app = try await make([single()])
        await app.backend.failWrites(with: CalendarError.accessNotGranted)
        try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        await app.engine.refresh()
        #expect(app.engine.status.problem == .accessNeeded && app.engine.status.lastWriteFailure == nil)
        await app.backend.failWrites(with: nil)
        try await expect(app, ["B 22@10+60"])
    }

    @Test(arguments: [false, true]) func readingDoesNotOverwriteAnUnsentEdit(reload: Bool) async throws {
        let app = try await make([single(), series()])
        try await app.engine.update(try await app.find("A", 22), EventPatch(time: at(23, 20)))
        try await app.engine.delete(try await app.find("S", 22))
        // Meanwhile someone renames both events elsewhere.
        var event = single(); event.title = "Renamed"
        var changed = series(); changed.title = "R"
        await app.backend.put(event, in: Self.main)
        await app.backend.put(changed, in: Self.main)
        if reload { await app.backend.expireCursors() }
        await app.backend.failWrites(with: BackendError.server(status: 503, message: ""))
        await app.engine.refresh()
        let expected = ["Renamed 23@20+60"] + [21, 23, 24, 25, 26, 27].map { "R \($0)@9+60" }
        #expect(try await app.grid().sorted() == (expected + ["Holiday 27@1+60"]).sorted())
        await app.backend.failWrites(with: nil)
        try await expect(app, expected)
    }

    @Test func aStartedEngineSendsByItself() async throws {
        let app = try await make([single()])
        await app.engine.start()
        try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        try await app.engine.update(try await app.find("B", 22), EventPatch(title: "C"))
        for _ in 0..<500 where try await app.store.hasCalendarWrites(account: app.account) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await app.backend.events(in: Self.main).map(\.title) == ["C"])
        await app.engine.stop()
    }
}

private extension EventTime {
    var start: Date? { if case let .timed(start, _, _) = self { start } else { nil } }
}
