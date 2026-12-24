import Foundation
import Synchronization
import Testing
import ZestCore
@testable import ZestStore
@testable import ZestDesktop

private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    calendar.locale = Locale(identifier: "en_GB")
    return calendar
}()

/// The 23rd of December, a Wednesday, unless told otherwise.
private func at(_ hour: Int, _ minute: Int = 0, day: Int = 23) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private func occurrence(_ id: Int64 = 1, _ start: Date = at(12), minutes: Double = 60, reminders: [Int] = [10], status: EventStatus = .confirmed,
                        response: AttendeeResponse? = nil, title: String = "Plan", location: String? = nil, url: String? = nil) -> EventOccurrence {
    let end = start.addingTimeInterval(minutes * 60)
    return EventOccurrence(id: "\(id):\(start.databaseMillis)", event: EventID(rawValue: id), calendar: CalendarID(rawValue: 1), account: AccountID(rawValue: 7),
                           seriesID: .init("e\(id)"), title: title, location: location, time: .timed(start: start, end: end, timeZone: nil), start: start, end: end,
                           isRecurring: false, status: status, myResponse: response, conferenceURL: url, isTransparent: false, reminders: reminders)
}

private func allDay(_ day: Int, reminders: [Int]) -> EventOccurrence {
    var event = occurrence(9, at(0, day: day), minutes: 1440, reminders: reminders)
    let start = CalendarDay(year: 2026, month: 12, day: day)
    event.time = .allDay(start: start, end: start.adding(days: 1))
    return event
}

@Suite struct ReminderPlanning {
    private func isDue(_ event: EventOccurrence, _ now: Date) -> Bool { !EventReminderPlanner.plan(for: [event], now: now, shown: []).due.isEmpty }

    @Test func dueFromItsMomentUntilShortlyAfterTheStart() {
        let event = occurrence()
        #expect(!isDue(event, at(11, 49)) && isDue(event, at(11, 50)) && isDue(event, at(12)) && isDue(event, at(12, 4)))
        #expect(!isDue(event, at(12, 5)) && !isDue(event, at(12, 30)))
        // Never after the end; an event without length still reminds at its start.
        #expect(isDue(occurrence(minutes: 2), at(12, 1)) && !isDue(occurrence(minutes: 2), at(12, 2)))
        #expect(isDue(occurrence(minutes: 0, reminders: [0]), at(12)) && !isDue(occurrence(minutes: 0, reminders: [0]), at(12, 1)))
    }

    @Test func someEventsDoNotRemind() {
        #expect(!isDue(occurrence(status: .cancelled), at(11, 55)) && !isDue(occurrence(response: .declined), at(11, 55)))
        #expect(!isDue(occurrence(reminders: []), at(11, 55)))
        #expect(isDue(occurrence(response: .needsAction), at(11, 55)) && isDue(occurrence(status: .tentative, response: .tentative), at(11, 55)))
        // An all-day event reminds only if told to: at nine the day before.
        #expect(!isDue(allDay(24, reminders: []), at(23, 55)))
        #expect(!isDue(allDay(24, reminders: [900]), at(8, 59)) && isDue(allDay(24, reminders: [900]), at(9)))
    }

    @Test func whatHasBeenShownIsNotDueAgain() throws {
        let event = occurrence(reminders: [10, 30, 0]), other = occurrence(2, at(11, 45), reminders: [20])
        let plan = EventReminderPlanner.plan(for: [event, other], now: at(11, 35), shown: [])
        #expect(plan.due.map(\.occurrence) == [other, event] && plan.next == at(11, 50))
        let shown = plan.due.reduce(into: Set()) { $0.formUnion($1.keys) }
        #expect(EventReminderPlanner.plan(for: [event, other], now: at(11, 36), shown: shown) == EventReminderPlan(due: [], next: at(11, 50)))
        // Two missed at once are one notification.
        let late = try #require(EventReminderPlanner.plan(for: [event], now: at(11, 55), shown: []).due.first)
        #expect(late.keys == [EventReminderKey(event, minutes: 10), EventReminderKey(event, minutes: 30)])
        // An edited event is the same one, a moved event is not.
        var edited = event
        edited.event = EventID(rawValue: 5); edited.title = "Other"
        #expect(EventReminderKey(edited, minutes: 10) == EventReminderKey(event, minutes: 10))
        #expect(EventReminderKey(occurrence(1, at(13)), minutes: 10) != EventReminderKey(event, minutes: 10))
        #expect(EventReminderPlanner.plan(for: [event], now: at(13), shown: []) == EventReminderPlan(due: [], next: nil))
    }

    @Test func theText() {
        func subtitle(_ event: EventOccurrence, _ now: Date) -> String { MailNotification.reminder(of: event, now: now, calendar: calendar).subtitle }
        let event = occurrence(location: "Room Lisbon", url: "https://meet.example/abc")
        let made = MailNotification.reminder(of: event, now: at(11, 50), calendar: calendar)
        #expect(made.title == "Plan" && made.subtitle == "In 10 minutes" && made.body == "Room Lisbon")
        #expect(made.url == URL(string: "https://meet.example/abc") && made.actions == [.join] && made.hasActions)
        #expect(made.target == .event(AccountID(rawValue: 7), event.id))
        #expect(subtitle(event, at(11, 59)) == "In 1 minute" && subtitle(event, at(12)) == "Now" && subtitle(event, at(12, 3)) == "Now")
        #expect(subtitle(event, at(9)) == "Today at 12:00" && subtitle(event, at(12, day: 22)) == "Tomorrow at 12:00")
        #expect(subtitle(event, at(12, day: 13)).hasSuffix("at 12:00") && subtitle(event, at(12, day: 13)).contains("23 Dec"))
        #expect(subtitle(allDay(24, reminders: [900]), at(9)) == "Tomorrow" && subtitle(allDay(23, reminders: [0]), at(0)) == "Today")
        // Only a web page can be joined.
        for url in [nil, "", "tel:+1", "file:///etc/hosts"] {
            let plain = MailNotification.reminder(of: occurrence(title: "", url: url), now: at(11, 50), calendar: calendar)
            #expect(plain.url == nil && !plain.hasActions && plain.title == "(No title)" && plain.body == "")
        }
    }
}

/// Time that passes only when told to.
private final class TestClock: Sendable {
    private let time: Mutex<Date>
    init(_ date: Date) { time = Mutex(date) }
    var now: Date { time.withLock { $0 } }
    func set(_ date: Date) { time.withLock { $0 = date } }
    func sleep(_ seconds: TimeInterval) async throws {
        let end = now.addingTimeInterval(seconds)
        while now < end { try await Task.sleep(for: .milliseconds(2)) }
    }
}

@MainActor @Suite struct Reminding {
    @MainActor private final class Desk {
        let store: Store, account: AccountID, calendarID: CalendarID, center = FakeNotificationCenter()
        let clock = TestClock(at(9)), suite = "zest-reminders-\(UUID().uuidString)"
        let settings: UserDefaults
        private(set) var notifier: EventReminderNotifier

        init(_ events: [RemoteEvent]) async throws {
            store = try Store.inMemory()
            account = try await store.openAccount(kind: "test", email: "me@example.com")
            try await store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", isPrimary: true, canEdit: true, defaultReminders: [10])], account: account)
            calendarID = try await store.calendarsToSync(of: account)[0].id
            settings = UserDefaults(suiteName: suite)!
            notifier = Self.notifier(store, center, settings, clock)
            try await put(events)
            notifier.setAccounts([account])
            notifier.start()
        }
        deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

        private static func notifier(_ store: Store, _ center: FakeNotificationCenter, _ settings: UserDefaults, _ clock: TestClock) -> EventReminderNotifier {
            EventReminderNotifier(store: store, center: center, settings: settings, calendar: { calendar }, now: { clock.now }, sleep: { try await clock.sleep($0) })
        }

        func put(_ events: [RemoteEvent], removing: [String] = []) async throws {
            try await store.apply(CalendarChanges(upserts: events, removals: removing.map { .init($0) }, nextCursor: SyncCursor(rawValue: Data())), to: calendarID, replacing: false)
        }

        func relaunch() {
            notifier.stop()
            notifier = Self.notifier(store, center, settings, clock)
            notifier.setAccounts([account])
            notifier.start()
        }

        func expect(posted: [String], visible: [String]? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<1000 where center.posted.map(\.title) != posted || center.visible.map(\.title) != visible ?? posted { try await Task.sleep(for: .milliseconds(5)) }
            // Nothing more comes.
            try await Task.sleep(for: .milliseconds(60))
            #expect(center.posted.map(\.title) == posted, sourceLocation: sourceLocation)
            #expect(center.visible.map(\.title) == visible ?? posted, sourceLocation: sourceLocation)
        }
    }

    private func event(_ id: String, _ start: Date, _ reminders: EventReminders = .calendarDefault, recurrence: [String] = []) -> RemoteEvent {
        RemoteEvent(id: .init(id), title: id, time: .timed(start: start, end: start.addingTimeInterval(3600), timeZone: "Europe/Berlin"), recurrence: recurrence,
                    conferenceURL: "https://meet.example/\(id)", reminders: reminders)
    }

    @Test func remindsInTimeAndOnce() async throws {
        let desk = try await Desk([event("A", at(10)), event("B", at(12), .custom([30])), event("Off", at(10), .off)])
        try await desk.expect(posted: [])
        desk.clock.set(at(9, 50))
        try await desk.expect(posted: ["A"])
        #expect(desk.center.posted[0].subtitle == "In 10 minutes" && desk.center.posted[0].actions == [.join] && desk.center.permissionRequests == 1)
        desk.clock.set(at(11, 31))
        try await desk.expect(posted: ["A", "B"])
        #expect(desk.center.posted[1].subtitle == "In 29 minutes")
        // The target leads back to the event.
        guard case let .event(_, id)? = NotificationTarget(identifier: desk.center.posted[1].target.identifier) else { Issue.record("not an event"); return }
        #expect(try await desk.store.occurrence(id).fetch()?.title == "B")

        desk.relaunch()
        try await desk.expect(posted: ["A", "B"])
        // Moved: a new reminder for the new time, and the old one is gone.
        try await desk.put([event("B", at(13), .custom([30]))])
        try await desk.expect(posted: ["A", "B"], visible: ["A"])
        desk.clock.set(at(12, 30))
        try await desk.expect(posted: ["A", "B", "B"], visible: ["A", "B"])
        desk.notifier.stop()
    }

    @Test func missedWhileClosed() async throws {
        let desk = try await Desk([event("Soon", at(12)), event("Long ago", at(10))])
        desk.notifier.stop()
        desk.clock.set(at(12, 3))
        desk.relaunch()
        try await desk.expect(posted: ["Soon"])
        #expect(desk.center.posted[0].subtitle == "Now")
        desk.notifier.stop()
    }

    @Test func aDeletedEventTakesItsReminderBack() async throws {
        let desk = try await Desk([event("A", at(10)), event("S", at(10, day: 21), recurrence: ["RRULE:FREQ=DAILY"])])
        desk.clock.set(at(9, 55))
        try await desk.expect(posted: ["A", "S"])
        let foreign = MailNotification(target: .event(AccountID(rawValue: 99), "1:1"), title: "Foreign", subtitle: "", body: "", group: "")
        await desk.center.post(foreign)
        try await desk.put([], removing: ["A"])
        try await desk.expect(posted: ["A", "S", "Foreign"], visible: ["S", "Foreign"])
        // One occurrence of the series is cancelled.
        try await desk.put([RemoteEvent(id: .init("S1"), time: .timed(start: at(10), end: at(10), timeZone: nil), masterID: .init("S"), originalStart: .instant(at(10)), status: .cancelled)])
        try await desk.expect(posted: ["A", "S", "Foreign"], visible: ["Foreign"])
        // Days go by, and the series goes on.
        desk.clock.set(at(9, 50, day: 29))
        try await desk.expect(posted: ["A", "S", "Foreign", "S"], visible: ["Foreign", "S"])
        desk.notifier.stop()
    }

    @Test func accountsAndTheSwitch() async throws {
        let desk = try await Desk([event("A", at(10)), event("B", at(11))])
        desk.notifier.isEnabled = false
        desk.clock.set(at(9, 55))
        try await desk.expect(posted: [])
        desk.notifier.isEnabled = true
        try await desk.expect(posted: ["A"])
        desk.notifier.setAccounts([])
        desk.clock.set(at(10, 55))
        try await desk.expect(posted: ["A"])
        await desk.notifier.removeAll(of: desk.account)
        #expect(desk.center.visible.isEmpty)
        desk.notifier.stop()
    }
}
