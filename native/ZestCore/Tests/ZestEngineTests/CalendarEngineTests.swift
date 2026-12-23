import Foundation
import Testing
import ZestCore
import ZestStore
@testable import ZestEngine

struct CalendarEngineTests {
    let zone = TimeZone(identifier: "Europe/Berlin")!
    let main = RemoteCalendarID("main")

    private var now: Date { CalendarDay(year: 2026, month: 12, day: 23).start(in: zone).addingTimeInterval(12 * 3600) }
    private var week: DateInterval {
        DateInterval(start: CalendarDay(year: 2026, month: 12, day: 21).start(in: zone), end: CalendarDay(year: 2026, month: 12, day: 28).start(in: zone))
    }

    private func event(_ id: String, _ title: String, day: Int = 22, recurrence: [String] = []) -> RemoteEvent {
        let start = CalendarDay(year: 2026, month: 12, day: day).start(in: zone).addingTimeInterval(10 * 3600)
        return RemoteEvent(id: .init(id), title: title, time: .timed(start: start, end: start.addingTimeInterval(3600), timeZone: zone.identifier),
                           recurrence: recurrence)
    }

    private func make(_ events: [RemoteEvent]) async throws -> (Store, FakeCalendarBackend, CalendarEngine) {
        let store = try Store.inMemory()
        let account = try await store.openAccount(kind: "test", email: "me@example.com")
        let backend = FakeCalendarBackend(calendars: [RemoteCalendar(id: main, name: "Main", isPrimary: true)], events: [main: events])
        let now = now
        return (store, backend, CalendarEngine(store: store, account: account, backend: backend, now: { now }))
    }

    private func titles(_ store: Store) async throws -> [String] {
        try await store.occurrences(in: week, zone: zone).fetch().map(\.title)
    }

    @Test func firstLoadThenOnlyChanges() async throws {
        let (store, backend, engine) = try await make([event("a", "A"), event("b", "B", day: 24)])
        await engine.refresh()
        #expect(try await titles(store) == ["A", "B"])
        #expect(engine.status.problem == nil && engine.status.lastSyncedAt == now && !engine.status.isSyncing)

        await backend.put(event("a", "A moved", day: 25), in: main)
        await backend.remove(.init("b"), from: main)
        await backend.put(event("c", "C", day: 21, recurrence: ["RRULE:FREQ=DAILY;COUNT=2"]), in: main)
        await engine.refresh()
        #expect(try await titles(store) == ["C", "C", "A moved"])
    }

    @Test func aStaleCursorReloadsTheCalendar() async throws {
        let (store, backend, engine) = try await make([event("a", "A"), event("b", "B", day: 24)])
        await engine.refresh()
        // B is deleted, but the server no longer remembers that.
        await backend.remove(.init("b"), from: main)
        await backend.expireCursors()
        await engine.refresh()
        #expect(try await titles(store) == ["A"])
        #expect(engine.status.problem == nil)
    }

    @Test func refusalsBecomeProblemsAndKeepWhatIsLoaded() async throws {
        let (store, backend, engine) = try await make([event("a", "A")])
        await engine.refresh()
        let cases: [(any Error, CalendarStatus.Problem)] = [
            (CalendarError.accessNotGranted, .accessNeeded),
            (CalendarError.serviceUnavailable("Calendar API is disabled"), .unavailable("Calendar API is disabled")),
            (BackendError.offline, .offline),
            (BackendError.authenticationRequired, .signInNeeded),
        ]
        for (error, problem) in cases {
            await backend.fail(with: error)
            await engine.refresh()
            #expect(engine.status.problem == problem)
            #expect(engine.status.lastSyncedAt == now)
        }
        #expect(try await titles(store) == ["A"])
        await backend.fail(with: nil)
        await engine.refresh()
        #expect(engine.status.problem == nil)
    }

    @Test func aCalendarThatLeftTheListLosesItsEvents() async throws {
        let (store, backend, engine) = try await make([event("a", "A")])
        await engine.refresh()
        await backend.setCalendars([RemoteCalendar(id: .init("other"), name: "Other")])
        await engine.refresh()
        #expect(try await titles(store).isEmpty)
        #expect(try await store.calendars().fetch().map(\.name) == ["Other"])
    }

    @Test func startSynchronizesAndStatusesAreAnnounced() async throws {
        let (store, _, engine) = try await make([event("a", "A")])
        var statuses = engine.statuses().makeAsyncIterator()
        #expect(await statuses.next() == CalendarStatus())
        await engine.start()
        while let status = await statuses.next(), status.lastSyncedAt == nil {}
        #expect(try await titles(store) == ["A"])
        await engine.stop()
    }

    @Test func theDemoCalendarHasAWeekWorthShowing() async throws {
        let store = try Store.inMemory()
        let account = try await store.openAccount(kind: "test", email: "me@example.com")
        let now = now
        let backend = FakeCalendarBackend.demo(owner: .init(name: "Me", email: "me@example.com"), now: now, zone: zone)
        await CalendarEngine(store: store, account: account, backend: backend, now: { now }).refresh()
        let found = try await store.occurrences(in: week, zone: zone).fetch()
        // Five standups minus the cancelled Friday, one of them moved.
        #expect(found.filter { $0.title == "Team standup" }.count == 4)
        #expect(found.contains { $0.title == "Pricing sync" && $0.myResponse == .needsAction })
        #expect(found.contains { $0.title == "Release 4.2" && $0.isAllDay })
        #expect(try await store.calendars().fetch().count == 3)
    }
}
