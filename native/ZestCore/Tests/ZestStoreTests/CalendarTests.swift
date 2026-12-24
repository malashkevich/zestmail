import Foundation
import GRDB
import Testing
import ZestCore
@testable import ZestStore

struct CalendarTests {
    let zone = TimeZone(identifier: "Europe/Berlin")!

    private func date(_ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func timed(_ day: Int, _ hour: Int, minutes: Int = 60) -> EventTime {
        .timed(start: date(day, hour), end: date(day, hour, minutes), timeZone: zone.identifier)
    }

    private func week() -> DateInterval { DateInterval(start: date(21), end: date(28)) }

    private func cursor(_ text: String = "c") -> SyncCursor { SyncCursor(rawValue: Data(text.utf8)) }

    /// An account with one calendar.
    private func make(email: String = "me@example.com", store: Store? = nil) async throws -> (Store, AccountID, CalendarID) {
        let store = try store ?? Store.inMemory()
        let account = try await store.openAccount(kind: "test", email: email)
        try await store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", colorHex: "#112233", isPrimary: true, canEdit: true)],
                                      account: account)
        let calendar = try await store.calendarsToSync(of: account)[0].id
        return (store, account, calendar)
    }

    @Test func calendarsKeepTheUsersSettingsAcrossAReload() async throws {
        let (store, account, main) = try await make()
        try await store.setCalendarVisible(main, false)
        try await store.setCalendarColor(main, "#abcdef")
        try await store.apply(CalendarChanges(upserts: [RemoteEvent(id: .init("a"), title: "A", time: timed(22, 10))], nextCursor: cursor()),
                              to: main, replacing: true)
        try await store.saveCalendars([
            RemoteCalendar(id: .init("main"), name: "Renamed", colorHex: "#445566", isPrimary: true, canEdit: true),
            RemoteCalendar(id: .init("team"), name: "Team", isSelected: false),
        ], account: account)
        let calendars = try await store.calendars().fetch()
        #expect(calendars.map(\.name) == ["Renamed", "Team"])
        #expect(calendars.map(\.isVisible) == [false, false])
        #expect(calendars.map(\.colorHex) == ["#abcdef", nil])
        #expect(calendars[0].accountEmail == "me@example.com")
        #expect(try await store.calendarsToSync(of: account).map(\.cursor) == [cursor(), nil])

        // A calendar that left the list takes its events with it.
        try await store.saveCalendars([RemoteCalendar(id: .init("team"), name: "Team")], account: account)
        #expect(try await store.calendars().fetch().map(\.name) == ["Team"])
        #expect(try await store.eventDetails(EventID(rawValue: 1)).fetch() == nil)
    }

    @Test func aSeriesIsExpandedAndItsExceptionsReplaceOccurrences() async throws {
        let (store, _, main) = try await make()
        try await store.apply(CalendarChanges(upserts: [
            RemoteEvent(id: .init("standup"), title: "Standup", time: timed(1, 9, minutes: 15), recurrence: ["RRULE:FREQ=WEEKLY;BYDAY=MO,WE,FR"]),
            // Wednesday moved to the afternoon, Friday cancelled.
            RemoteEvent(id: .init("standup-wed"), title: "Standup (late)", time: timed(23, 15, minutes: 15),
                        masterID: .init("standup"), originalStart: .instant(date(23, 9))),
            RemoteEvent(id: .init("standup-fri"), time: .timed(start: date(25, 9), end: date(25, 9), timeZone: nil),
                        masterID: .init("standup"), originalStart: .instant(date(25, 9)), status: .cancelled),
            RemoteEvent(id: .init("lunch"), title: "Lunch", time: timed(22, 13)),
            RemoteEvent(id: .init("old"), title: "Old", time: timed(1, 13)),
        ], nextCursor: cursor()), to: main, replacing: true)

        let found = try await store.occurrences(in: week(), zone: zone).fetch()
        #expect(found.map(\.title) == ["Standup", "Lunch", "Standup (late)"])
        #expect(found.map(\.start) == [date(21, 9), date(22, 13), date(23, 15)])
        #expect(found.map(\.isRecurring) == [true, false, true])
        #expect(Set(found.map(\.id)).count == 3)
    }

    @Test func allDayEventsRunFromTheViewersMidnight() async throws {
        let (store, _, main) = try await make()
        let monday = CalendarDay(year: 2026, month: 12, day: 28)
        try await store.apply(CalendarChanges(upserts: [
            RemoteEvent(id: .init("trip"), title: "Trip", time: .allDay(start: monday, end: monday.adding(days: 2))),
            RemoteEvent(id: .init("sunday"), title: "Sunday", time: .allDay(start: monday.adding(days: -1), end: monday)),
        ], nextCursor: cursor()), to: main, replacing: true)
        let found = try await store.occurrences(in: week(), zone: zone).fetch()
        // The window ends at Monday's midnight in Berlin: the trip is not in it, though its UTC midnight is earlier
        // in Tokyo.
        #expect(found.map(\.title) == ["Sunday"])
        #expect(found[0].start == date(27) && found[0].end == date(28) && found[0].isAllDay)
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        #expect(try await store.occurrences(in: DateInterval(start: date(28), end: date(29)), zone: tokyo).fetch().map(\.title) == ["Trip"])
    }

    @Test func changesAreAppliedAndHiddenCalendarsAreLeftOut() async throws {
        let (store, account, main) = try await make()
        let guests = [EventAttendee(email: "me@example.com", response: .tentative, isSelf: true), EventAttendee(email: "ann@example.com", name: "Ann")]
        try await store.apply(CalendarChanges(upserts: [
            RemoteEvent(id: .init("a"), title: "A", time: timed(22, 10)),
            RemoteEvent(id: .init("series"), title: "Series", time: timed(21, 8), recurrence: ["RRULE:FREQ=DAILY"]),
            RemoteEvent(id: .init("series-x"), title: "Moved", time: timed(22, 18), masterID: .init("series"), originalStart: .instant(date(22, 8))),
        ], nextCursor: cursor("1")), to: main, replacing: true)
        try await store.apply(CalendarChanges(upserts: [
            RemoteEvent(id: .init("a"), title: "A2", location: "Room", notes: "Notes", time: timed(22, 11),
                        organizer: .init(name: "Ann", email: "ann@example.com"), attendees: guests,
                        conferenceURL: "https://meet.example/x", webURL: "https://calendar.example/a"),
        ], removals: [.init("series")], nextCursor: cursor("2")), to: main, replacing: false)

        let found = try await store.occurrences(in: week(), zone: zone).fetch()
        #expect(found.map(\.title) == ["A2"])
        #expect(found[0].myResponse == .tentative && found[0].conferenceURL == "https://meet.example/x")
        let details = try #require(try await store.eventDetails(found[0].event).fetch())
        #expect(details.attendees == guests && details.organizer?.name == "Ann" && details.notes == "Notes" && details.location == "Room")
        #expect(details.calendar.name == "Main" && details.webURL == "https://calendar.example/a")
        #expect(try await store.calendarsToSync(of: account)[0].cursor == cursor("2"))

        try await store.setCalendarVisible(main, false)
        #expect(try await store.occurrences(in: week(), zone: zone).fetch().isEmpty)
        try await store.resetCalendarCursors(of: account)
        #expect(try await store.calendarsToSync(of: account)[0].cursor == nil)
    }

    @Test func calendarsOfSeveralAccountsAreReadTogetherAndRemovedWithTheirAccount() async throws {
        let (store, first, a) = try await make()
        let (_, _, b) = try await make(email: "other@example.com", store: store)
        try await store.apply(CalendarChanges(upserts: [RemoteEvent(id: .init("x"), title: "Mine", time: timed(22, 10))], nextCursor: cursor()), to: a, replacing: true)
        try await store.apply(CalendarChanges(upserts: [RemoteEvent(id: .init("x"), title: "Theirs", time: timed(22, 10))], nextCursor: cursor()), to: b, replacing: true)
        #expect(try await store.occurrences(in: week(), zone: zone).fetch().map(\.title) == ["Mine", "Theirs"])
        #expect(try await store.calendars().fetch().map(\.accountEmail) == ["me@example.com", "other@example.com"])
        try await store.removeAccount(first)
        #expect(try await store.occurrences(in: week(), zone: zone).fetch().map(\.title) == ["Theirs"])
    }

    @Test func detailsTellAnExceptionAndDescribeItsSeries() async throws {
        let (store, _, main) = try await make()
        let rule = ["RRULE:FREQ=DAILY"]
        try await store.apply(CalendarChanges(upserts: [
            RemoteEvent(id: .init("a"), title: "A", time: timed(22, 13)),
            RemoteEvent(id: .init("s"), title: "S", time: timed(14, 9), recurrence: rule),
            RemoteEvent(id: .init("s-22"), title: "Moved", time: timed(22, 15), masterID: .init("s"), originalStart: .instant(date(22, 9))),
            RemoteEvent(id: .init("x-22"), title: "Invited once", time: timed(22, 17), masterID: .init("x"), originalStart: .instant(date(22, 17))),
        ], nextCursor: cursor()), to: main, replacing: true)
        var found: [String: EventDetails] = [:]
        for event in try await store.occurrences(in: week(), zone: zone).fetch() {
            found[event.title] = try await store.eventDetails(event.event).fetch()
        }
        let series = EventDetails.Series(time: timed(14, 9), recurrence: rule)
        #expect(found["A"]?.isException == false && found["A"]?.series == nil)
        #expect(found["S"]?.isException == false && found["S"]?.series == series)
        #expect(found["Moved"]?.isException == true && found["Moved"]?.series == series && found["Moved"]?.time == timed(22, 15))
        #expect(found["Invited once"]?.isException == true && found["Invited once"]?.series == nil)
    }

    @Test func anUnsentWriteSurvivesTheUpgradeOfTheQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "zest-upgrade-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let old = try DatabaseQueue(path: directory.appending(path: "mail.sqlite").path(percentEncoded: false))
            try Schema.migrator.migrate(old, upTo: "v6-calendar-writes")
            try await old.write { db in
                try db.execute(sql: """
                    INSERT INTO account (id, kind, email, created_at) VALUES (1, 'test', 'me@example.com', 0);
                    INSERT INTO calendar (id, account_id, remote_id, name, can_edit, cursor) VALUES (1, 1, 'main', 'Main', 1, x'01');
                    INSERT INTO calendar_event (calendar_id, remote_id, title, is_all_day, start_at, end_at) VALUES (1, 'a', 'New', 0, 0, 1000);
                    """)
                // The fallback as the first version wrote it: actions without calendars.
                try db.execute(sql: """
                    INSERT INTO calendar_write (calendar_id, root_remote_id, group_id, kind, write_json, fallback_json, created_at) VALUES (1, 'a', 'g', 'update', ?, ?, 0)
                    """, arguments: [
                        #"{"action":{"patch":{"_0":{"event":{"_0":"a"}},"_1":{"title":"New","restores":false}}},"notify":"none","requestID":"r"}"#,
                        #"[{"delete":{"_0":{"event":{"_0":"b"}}}}]"#,
                    ])
            }
            try old.close()
        }
        let store = try Store.open(directory: directory)
        let account = AccountID(rawValue: 1)
        // Every calendar is read again, to learn what was not stored before.
        #expect(try await store.calendarsToSync(of: account).map(\.cursor) == [nil])
        let write = try #require(try await store.takeCalendarWrite(account: account))
        #expect(write.write?.action == .patch(.event(.init("a")), EventPatch(title: "New")))
        _ = try await store.failCalendarWrite(write)
        #expect(try await store.takeCalendarWrite(account: account)?.write?.action == .delete(.event(.init("b"))))
    }
}
