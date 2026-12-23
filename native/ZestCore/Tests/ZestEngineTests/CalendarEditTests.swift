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
    private static let main = RemoteCalendarID("main"), readOnly = RemoteCalendarID("holidays")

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

    @Test func undoOfADeletionRestoresSomeoneElsesEventInsteadOfCopyingIt() async throws {
        var event = single(); event.organizer = EmailAddress(email: "ann@example.com")
        let app = try await make([event])
        let token = try await app.engine.delete(try await app.find("A", 22))
        await app.engine.refresh()
        try await app.engine.undo(token)
        // The fake server forgets deleted events, so here restoring is refused; what matters is that no copy is made.
        await app.engine.refresh()
        #expect(app.engine.status.lastWriteFailure?.kind == .undo)
        #expect(await app.backend.events(in: Self.main).isEmpty)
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
        #expect(await app.backend.writes.count == 3)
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
            let event = try await app.backend.apply(write.write, in: write.calendar)
            _ = try await app.store.confirmCalendarWrite(write.id, event: event)
        }
        let insert = try #require(try await app.store.takeCalendarWrite(account: app.account))
        guard case .insert = insert.write.action else { Issue.record("not the insert"); return }
        #expect(try await app.store.failCalendarWrite(insert.id) == "F")
        try await expect(app, before.filter { $0 != "Holiday 27@1+60" })
    }

    @Test func serverFailuresAreRetriedAFewTimes() async throws {
        let app = try await make([single()])
        await app.backend.failWrites(with: BackendError.server(status: 503, message: ""))
        try await app.engine.update(try await app.find("A", 22), EventPatch(title: "B"))
        for _ in 0..<4 {
            await app.engine.refresh()
            #expect(try await app.find("B", 22).title == "B" && app.engine.status.lastWriteFailure == nil)
        }
        await app.engine.refresh()
        #expect(try await app.find("A", 22).title == "A" && app.engine.status.lastWriteFailure != nil)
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
