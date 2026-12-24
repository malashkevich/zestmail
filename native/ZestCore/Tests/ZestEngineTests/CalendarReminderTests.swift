import Foundation
import Testing
@testable import ZestCore
import ZestStore
@testable import ZestEngine

/// Reminders and guests' time through the engine.
struct CalendarReminderTests {
    private static let main = RemoteCalendarID("main")
    private let zone = TimeZone(identifier: "Europe/Berlin")!
    private func at(_ day: Int, _ hour: Int) -> EventTime {
        let start = CalendarDay(year: 2026, month: 12, day: day).start(in: zone).addingTimeInterval(TimeInterval(hour * 3600))
        return .timed(start: start, end: start.addingTimeInterval(3600), timeZone: zone.identifier)
    }

    private func make(_ events: [RemoteEvent] = []) async throws -> (Store, FakeCalendarBackend, CalendarEngine, CalendarID) {
        let store = try Store.inMemory()
        let account = try await store.openAccount(kind: "test", email: "me@example.com")
        let backend = FakeCalendarBackend(calendars: [RemoteCalendar(id: Self.main, name: "Main", isPrimary: true, canEdit: true, defaultReminders: [10])], events: [Self.main: events])
        let now = CalendarDay(year: 2026, month: 12, day: 23).start(in: zone)
        let engine = CalendarEngine(store: store, account: account, backend: backend, now: { now })
        await engine.refresh()
        return (store, backend, engine, try #require(try await store.calendars().fetch().first).id)
    }

    /// The reminders of every occurrence, by day.
    private func reminders(_ store: Store) async throws -> [Int: [Int]] {
        let window = DateInterval(start: CalendarDay(year: 2026, month: 12, day: 21).start(in: zone), end: CalendarDay(year: 2026, month: 12, day: 28).start(in: zone))
        let found = try await store.occurrences(in: window, zone: zone).fetch()
        return Dictionary(uniqueKeysWithValues: found.map { (CalendarDay($0.start, in: zone).day, $0.reminders) })
    }

    private func occurrence(_ store: Store, _ day: Int) async throws -> EventOccurrence {
        let start = CalendarDay(year: 2026, month: 12, day: day).start(in: zone)
        return try #require(try await store.occurrences(in: DateInterval(start: start, duration: 86_400), zone: zone).fetch().first)
    }

    @Test func setChangeAndUndo() async throws {
        let (store, backend, engine, calendar) = try await make()
        try await engine.create(EventDraft(title: "A", time: at(22, 9), reminders: .custom([30, 5, 30])), in: calendar)
        #expect(try await reminders(store) == [22: [5, 30]])
        await engine.refresh()
        #expect(await backend.events(in: Self.main).map(\.reminders) == [.custom([5, 30])])

        let edit = try await engine.update(try await occurrence(store, 22), EventPatch(reminders: .calendarDefault))
        #expect(try await reminders(store) == [22: [10]])
        await engine.refresh()
        #expect(await backend.events(in: Self.main).map(\.reminders) == [.calendarDefault])
        try await engine.undo(edit)
        #expect(try await reminders(store) == [22: [5, 30]])
        // Two unsent edits go as one.
        try await engine.update(try await occurrence(store, 22), EventPatch(reminders: .off))
        try await engine.update(try await occurrence(store, 22), EventPatch(title: "B"))
        await engine.refresh()
        #expect(try await reminders(store) == [22: []])
        #expect(await backend.events(in: Self.main).map(\.title) == ["B"])
    }

    @Test func aSeriesAndItsOccurrences() async throws {
        let (store, _, engine, _) = try await make([RemoteEvent(id: .init("s"), title: "S", time: at(21, 9), recurrence: ["RRULE:FREQ=DAILY;COUNT=5"])])
        try await engine.update(try await occurrence(store, 23), EventPatch(reminders: .off))
        await engine.refresh()
        #expect(try await reminders(store) == [21: [10], 22: [10], 23: [], 24: [10], 25: [10]])
        try await engine.update(try await occurrence(store, 21), EventPatch(reminders: .custom([60])), scope: .all)
        await engine.refresh()
        #expect(try await reminders(store) == [21: [60], 22: [60], 23: [], 24: [60], 25: [60]])
        try await engine.update(try await occurrence(store, 22), EventPatch(title: "T"), scope: .following)
        await engine.refresh()
        #expect(try await reminders(store) == [21: [60], 22: [60], 23: [], 24: [60], 25: [60]])
        // Deleted and restored with everything it had.
        let deletion = try await engine.delete(try await occurrence(store, 23))
        await engine.refresh()
        #expect(try await reminders(store)[23] == nil)
        try await engine.undo(deletion)
        await engine.refresh()
        #expect(try await reminders(store) == [21: [60], 22: [60], 23: [], 24: [60], 25: [60]])
    }

    @Test func guestsTimeComesFromTheServer() async throws {
        let (_, backend, engine, _) = try await make()
        let busy = at(22, 9).interval(in: zone), window = at(22, 8).interval(in: zone).start ..< busy.end
        await backend.setAvailability(["ann@example.com": .busy([busy])])
        let days = DateInterval(start: window.lowerBound, end: window.upperBound)
        #expect(try await engine.busyTimes(of: ["ann@example.com", "bob@example.com"], in: days) == ["ann@example.com": .busy([busy]), "bob@example.com": .unknown])
        await backend.fail(with: BackendError.offline)
        #expect(try await engine.busyTimes(of: [], in: days).isEmpty)
        do {
            _ = try await engine.busyTimes(of: ["ann@example.com"], in: days)
            Issue.record("no error")
        } catch {
            #expect(CalendarStatus.Problem(error) == .offline)
        }
        #expect(CalendarStatus.Problem(CancellationError()) == nil && CalendarStatus.Problem(CalendarError.accessNotGranted) == .accessNeeded)
    }
}
