import Foundation
import GRDB
import Testing
import ZestCore
@testable import ZestStore

struct CalendarSearchTests {
    let zone = TimeZone(identifier: "Europe/Berlin")!

    private func date(_ day: Int, _ hour: Int = 0, month: Int = 12, year: Int = 2026) -> Date {
        CalendarDay(year: year, month: month, day: day).start(in: zone).addingTimeInterval(TimeInterval(hour * 3600))
    }
    private func timed(_ day: Int, _ hour: Int, month: Int = 12) -> EventTime {
        .timed(start: date(day, hour, month: month), end: date(day, hour + 1, month: month), timeZone: zone.identifier)
    }
    /// Wednesday noon.
    private var now: Date { date(23, 12) }

    private func make(email: String = "me@example.com", store: Store? = nil, _ events: [RemoteEvent], defaults: [Int] = [10]) async throws -> (Store, AccountID, CalendarID) {
        let store = try store ?? Store.inMemory()
        let account = try await store.openAccount(kind: "test", email: email)
        try await store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", isPrimary: true, canEdit: true, defaultReminders: defaults)], account: account)
        let calendar = try await store.calendarsToSync(of: account)[0].id
        try await store.apply(CalendarChanges(upserts: events, nextCursor: SyncCursor(rawValue: Data())), to: calendar, replacing: true)
        return (store, account, calendar)
    }

    private func titles(_ store: Store, _ text: String) async throws -> [String] {
        try await store.searchEvents(text, now: now, zone: zone).fetch().map(\.title)
    }

    @Test func everyFieldInAnyCaseAndAlphabet() async throws {
        let (store, _, _) = try await make([
            RemoteEvent(id: .init("1"), title: "Ёлка и отчЁт", time: timed(24, 9)),
            RemoteEvent(id: .init("2"), title: "Lunch", location: "Café Lumen", time: timed(24, 13)),
            RemoteEvent(id: .init("3"), title: "Sync", notes: "<p>Quarterly&nbsp;<b>bud</b>get</p><a href=\"https://x.example\">Link</a>", time: timed(24, 15),
                        attendees: [EventAttendee(email: "jonas@northwind.example", name: "Jonas Weber"), EventAttendee(email: "olga@example.ru", name: "Ольга Смирнова")]),
            RemoteEvent(id: .init("4"), title: "Йога", time: timed(24, 18), organizer: EmailAddress(name: "Maya Chen", email: "maya@northwind.example")),
        ])
        for (text, expected) in [("ёлка", "Ёлка и отчЁт"), ("ОТЧЕТ", "Ёлка и отчЁт"), ("cafe", "Lunch"), ("CAFÉ lunch", "Lunch"), ("budget", "Sync"), ("weber sync", "Sync"),
                                 ("смирнова quarterly", "Sync"), ("jonas@north", "Sync"), ("йог", "Йога"), ("И\u{306}ОГА", "Йога"), ("maya", "Йога")] {
            #expect(try await titles(store, text) == [expected], "\(text)")
        }
        // All words have to be there, and neither the markup nor an empty query matches anything.
        for text in ["lunch budget", "href", "", "  "] { #expect(try await titles(store, text).isEmpty, "\(text)") }
        #expect(try await titles(store, "northwind") == ["Sync", "Йога"])
    }

    @Test func upcomingFirstThenTheMostRecent() async throws {
        let (store, _, _) = try await make([(10, "x old"), (22, "x yesterday"), (30, "x later"), (24, "x soon")].map {
            RemoteEvent(id: .init($0.1), title: $0.1, time: timed($0.0, 9))
        } + [RemoteEvent(id: .init("now"), title: "x now", time: timed(23, 11).lasting(hours: 3))])
        #expect(try await titles(store, "x") == ["x now", "x soon", "x later", "x yesterday", "x old"])
        #expect(try await store.searchEvents("x", now: now, zone: zone, limit: 2).fetch().map(\.title) == ["x now", "x soon"])
    }

    @Test func aSeriesComesOnceAsItsNearestOccurrence() async throws {
        let (store, _, _) = try await make([
            RemoteEvent(id: .init("d"), title: "Daily", time: timed(1, 9), recurrence: ["RRULE:FREQ=DAILY"]),
            // Tomorrow is cancelled, the day after is renamed.
            RemoteEvent(id: .init("d24"), time: timed(24, 9), masterID: .init("d"), originalStart: .instant(date(24, 9)), status: .cancelled),
            RemoteEvent(id: .init("d25"), title: "Party", time: timed(25, 20), masterID: .init("d"), originalStart: .instant(date(25, 9))),
            RemoteEvent(id: .init("e"), title: "Ended", time: timed(1, 9), recurrence: ["RRULE:FREQ=DAILY;COUNT=5"]),
            RemoteEvent(id: .init("y"), title: "Birthday", time: .allDay(start: CalendarDay(year: 1990, month: 12, day: 1), end: CalendarDay(year: 1990, month: 12, day: 2)),
                        recurrence: ["RRULE:FREQ=YEARLY"]),
        ])
        #expect(try await store.searchEvents("daily", now: now, zone: zone).fetch().map(\.start) == [date(26, 9)])
        #expect(try await store.searchEvents("party", now: now, zone: zone).fetch().map(\.start) == [date(25, 20)])
        #expect(try await store.searchEvents("ended", now: now, zone: zone).fetch().map(\.start) == [date(5, 9)])
        #expect(try await store.searchEvents("birthday", now: now, zone: zone).fetch().map(\.start) == [date(1, month: 12, year: 2027)])
    }

    @Test func accountsAndHiddenCalendars() async throws {
        let (store, first, calendar) = try await make([RemoteEvent(id: .init("1"), title: "Plan A", time: timed(24, 9))])
        let (_, second, _) = try await make(email: "other@example.com", store: store, [RemoteEvent(id: .init("1"), title: "Plan B", time: timed(24, 10))])
        #expect(try await titles(store, "plan") == ["Plan A", "Plan B"])
        #expect(try await store.searchEvents("plan", in: [second], now: now, zone: zone).fetch().map(\.account) == [second])
        #expect(try await store.searchEvents("plan", in: [], now: now, zone: zone).fetch().isEmpty)
        try await store.setCalendarVisible(calendar, false)
        #expect(try await titles(store, "plan") == ["Plan B"])
        #expect(try await store.searchEvents("plan", includingHidden: true, now: now, zone: zone).fetch().map(\.account) == [first, second])
    }

    @Test func anOccurrenceIsFoundByItsId() async throws {
        let (store, _, calendar) = try await make([
            RemoteEvent(id: .init("a"), title: "A", time: timed(24, 9)),
            RemoteEvent(id: .init("d"), title: "Daily", time: timed(1, 9), recurrence: ["RRULE:FREQ=DAILY"]),
        ])
        let found = try await store.occurrences(in: DateInterval(start: date(24), end: date(25)), zone: zone).fetch()
        #expect(found.count == 2)
        for occurrence in found { #expect(try await store.occurrence(occurrence.id, zone: zone).fetch() == occurrence) }
        let daily = try #require(found.first { $0.isRecurring })
        // Changed on its own, then cancelled.
        var exception = RemoteEvent(id: .init("d24"), title: "Moved", time: timed(24, 15), masterID: .init("d"), originalStart: .instant(date(24, 9)))
        for expected in ["Moved", nil] {
            try await store.apply(CalendarChanges(upserts: [exception], nextCursor: SyncCursor(rawValue: Data())), to: calendar, replacing: false)
            let now = try await store.occurrence(daily.id, zone: zone).fetch()
            #expect(now?.title == expected && (now == nil || now?.seriesID == daily.seriesID))
            exception.status = .cancelled
        }
        for id in ["", "1", "x:1", "999:1", "\(daily.event.rawValue):5"] { #expect(try await store.occurrence(id, zone: zone).fetch() == nil, "\(id)") }
    }

    @Test func remindersAreResolvedAgainstTheCalendar() async throws {
        let day = CalendarDay(year: 2026, month: 12, day: 24)
        let (store, account, calendar) = try await make([
            RemoteEvent(id: .init("1"), title: "1", time: timed(24, 1), reminders: .calendarDefault),
            RemoteEvent(id: .init("2"), title: "2", time: timed(24, 2), reminders: .off),
            RemoteEvent(id: .init("3"), title: "3", time: timed(24, 3), reminders: .custom([5, 60])),
            RemoteEvent(id: .init("4"), title: "4", time: timed(24, 4)),
            RemoteEvent(id: .init("5"), title: "5", time: .allDay(start: day, end: day.adding(days: 1)), reminders: .calendarDefault),
            RemoteEvent(id: .init("6"), title: "6", time: .allDay(start: day, end: day.adding(days: 1)), reminders: .custom([900])),
        ], defaults: [10, 30])
        let found = try await store.occurrences(in: DateInterval(start: date(24), end: date(25)), zone: zone).fetch().sorted { $0.title < $1.title }
        #expect(found.map(\.reminders) == [[10, 30], [], [5, 60], [], [], [900]])
        #expect(found.allSatisfy { $0.account == account })
        #expect(try await store.eventDetails(found[2].event).fetch()?.reminders == .custom([5, 60]))
        #expect(try await store.eventDetails(found[3].event).fetch().map { $0.reminders == nil } == true)
        #expect(try await store.calendars().fetch().map(\.defaultReminders) == [[10, 30]])
        // The defaults change on the server.
        try await store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", canEdit: true, defaultReminders: [])], account: account)
        #expect(try await store.calendars().fetch().map(\.id) == [calendar])
        #expect(try await store.occurrence(found[0].id, zone: zone).fetch()?.reminders == [])
    }

    @Test func theCalendarForNewEvents() async throws {
        let (store, first, _) = try await make([])
        let (_, second, _) = try await make(email: "Other@example.com", store: store, [])
        try await store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", isPrimary: true, canEdit: true),
                                       RemoteCalendar(id: .init("team"), name: "Team", canEdit: true), RemoteCalendar(id: .init("ro"), name: "RO")], account: second)
        let calendars = try await store.calendars().fetch()
        func pick(_ id: String?, account: AccountID? = nil) -> String? {
            let reference = id.map { CalendarReference(accountEmail: "other@example.com", calendar: .init($0)) }
            return calendars.forNewEvents(CalendarPreferences(defaultCalendar: reference), account: account).map { "\($0.account == first ? 1 : 2) \($0.name)" }
        }
        #expect(pick("team") == "2 Team" && pick("team", account: first) == "2 Team")
        #expect(pick("ro") == "1 Main" && pick("gone", account: second) == "2 Main" && pick(nil) == "1 Main")
        #expect([CalendarInfo]().forNewEvents(CalendarPreferences()) == nil)
    }

    @Test func anOldDatabaseLearnsAboutReminders() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "zest-upgrade-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let old = try DatabaseQueue(path: directory.appending(path: "mail.sqlite").path(percentEncoded: false))
            try Schema.migrator.migrate(old, upTo: "v8-invitations")
            try await old.write { db in
                try db.execute(sql: """
                    INSERT INTO account (id, kind, email, created_at) VALUES (1, 'test', 'me@example.com', 0);
                    INSERT INTO calendar (id, account_id, remote_id, name, can_edit, cursor) VALUES (1, 1, 'main', 'Main', 1, x'01');
                    INSERT INTO calendar_event (id, calendar_id, remote_id, title, is_all_day, start_at, end_at) VALUES (7, 1, 'a', 'New', 0, 0, 1000);
                    INSERT INTO calendar_server_state (calendar_id, root_remote_id, events_json) VALUES (1, 'a',
                        '[{"id":"a","title":"A","time":{"timed":{"start":0,"end":1}},"recurrence":[],"status":"confirmed","attendees":[],"isTransparent":false}]');
                    """)
                try db.execute(sql: "INSERT INTO calendar_write (calendar_id, root_remote_id, group_id, kind, write_json, created_at) VALUES (1, 'a', 'g', 'update', ?, 0)",
                               arguments: [#"{"action":{"patch":{"_0":{"event":{"_0":"a"}},"_1":{"title":"New","restores":false}}},"notify":"none","requestID":"r"}"#])
            }
            try old.close()
        }
        let store = try Store.open(directory: directory)
        let account = AccountID(rawValue: 1)
        #expect(try await store.calendarsToSync(of: account).map(\.cursor) == [nil])
        #expect(try await store.occurrence("7:0").fetch()?.reminders == [])
        // The unsent edit and the state under it are still readable.
        #expect(try await store.takeCalendarWrite(account: account)?.write?.action == .patch(.event(.init("a")), EventPatch(title: "New")))
        #expect(try await store.read { db in try Store.serverStates(in: CalendarID(rawValue: 1), db) }.first?.value.main?.title == "A")
    }
}

private extension EventTime {
    func lasting(hours: Int) -> EventTime {
        guard case let .timed(start, _, zone) = self else { return self }
        return .timed(start: start, end: start.addingTimeInterval(TimeInterval(hours * 3600)), timeZone: zone)
    }
}
