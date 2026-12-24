import Foundation
import Testing
import ZestCore
@testable import ZestStore

struct InvitationTests {
    /// Far ahead: what counts as upcoming depends on the clock.
    private static let start = CalendarDay(year: 2090, month: 1, day: 2).start(in: .gmt).addingTimeInterval(9 * 3600)
    private func at(_ day: Int, _ hour: Int = 0) -> Date { Self.start.addingTimeInterval(TimeInterval(day * 86_400 + hour * 3600)) }
    private func time(_ day: Int, _ hour: Int = 0) -> EventTime { .timed(start: at(day, hour), end: at(day, hour + 1), timeZone: "UTC") }
    private func stamp(_ day: Int, _ hour: Int = 0) -> String { OccurrenceKey.instant(at(day, hour)).basicForm }
    private let ann = EmailAddress(name: "Ann", email: "ann@example.com")

    private struct App {
        var box: Box, message: MessageID, calendar: CalendarID
        var store: Store { box.store }
        func put(_ events: [RemoteEvent]) async throws {
            try await store.apply(CalendarChanges(upserts: events, nextCursor: SyncCursor(rawValue: Data("c".utf8))), to: calendar, replacing: true)
        }
        func mail(_ ics: String?) async throws {
            try await store.saveBody(raw: Data("x".utf8), content: BodyContent(html: nil, text: "x", searchText: "x", preview: "x", parts: [], calendar: ics),
                                     message: message, account: box.account)
        }
        func invitation() async throws -> MessageInvitation? { try await store.invitation(of: message, zone: .gmt).fetch() }
    }

    private func make() async throws -> App {
        let box = try await makeBox()
        try await box.page([header("1")])
        try await box.store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", isPrimary: true, canEdit: true)], account: box.account)
        return App(box: box, message: try await box.store.localIDs([.init("1")], account: box.account)[0],
                   calendar: try await box.store.calendarsToSync(of: box.account)[0].id)
    }

    private func ics(_ lines: String, method: String = "REQUEST", sequence: Int = 1, guest: String = "ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:ME@example.com") -> String {
        "BEGIN:VCALENDAR\r\nMETHOD:\(method)\r\nBEGIN:VEVENT\r\nUID:u\r\nSUMMARY:Sync\r\nSEQUENCE:\(sequence)\r\n\(guest)\r\n\(lines)\r\nEND:VEVENT\r\nEND:VCALENDAR"
    }

    private func event(_ response: AttendeeResponse = .needsAction, sequence: Int = 1, recurrence: [String] = [], email: String = "me@example.com") -> RemoteEvent {
        RemoteEvent(id: .init("e"), title: "Sync", time: time(0), recurrence: recurrence, organizer: ann,
                    attendees: [EventAttendee(email: "ann@example.com", response: .accepted, isOrganizer: true), EventAttendee(email: email, response: response, isSelf: true)],
                    iCalUID: "u", sequence: sequence)
    }
    private func exception(_ day: Int, _ response: AttendeeResponse = .needsAction, status: EventStatus = .confirmed, sequence: Int = 1) -> RemoteEvent {
        RemoteEvent(id: .init("e\(day)"), title: "Later", time: time(day, 3), masterID: .init("e"), originalStart: .instant(at(day)), status: status,
                    attendees: status == .cancelled ? [] : [EventAttendee(email: "me@example.com", response: response, isSelf: true)], iCalUID: "u", sequence: sequence)
    }

    @Test func aMessageWithoutACalendarPartHasNoInvitation() async throws {
        let app = try await make()
        #expect(try await app.invitation() == nil)
        try await app.mail(nil)
        #expect(try await app.invitation() == nil)
        #expect(try await app.store.message(app.message).fetch()?.row.hasInvitation == false)
        try await app.mail(ics("DTSTART:\(stamp(0))"))
        #expect(try await app.store.message(app.message).fetch()?.row.hasInvitation == true)
        // Unreadable: the mark stays, there is just nothing to show.
        try await app.mail("BEGIN:VCALENDAR")
        #expect(try await app.invitation() == nil)
    }

    @Test func theEventIsFoundByItsUID() async throws {
        let app = try await make()
        try await app.mail(ics("DTSTART:\(stamp(0))"))
        var found = try #require(try await app.invitation())
        #expect(found.method == .request && found.standing == .notInCalendar && found.occurrence == nil && found.calendar == nil && !found.canAnswer)
        #expect(found.myResponse == .needsAction && found.event.title == "Sync" && found.answers.isEmpty)

        try await app.put([event(.tentative)])
        found = try #require(try await app.invitation())
        #expect(found.standing == .current && found.myResponse == .tentative && found.canAnswer && found.calendar?.name == "Main")
        let onGrid = try await app.store.occurrences(in: DateInterval(start: at(0), end: at(1)), zone: .gmt).fetch()
        #expect(onGrid == [try #require(found.occurrence)])

        try await app.put([event(sequence: 2)])
        #expect(try await app.invitation()?.standing == .outdated)
        try await app.put([event(sequence: 0)])
        #expect(try await app.invitation()?.standing == .calendarIsBehind)
        try await app.put([])
        #expect(try await app.invitation()?.standing == .notInCalendar)
    }

    @Test func anInvitationToOneOccurrenceLeadsToIt() async throws {
        let app = try await make()
        try await app.mail(ics("RECURRENCE-ID:\(stamp(2))\r\nDTSTART:\(stamp(2, 3))"))
        try await app.put([event(.accepted, recurrence: ["RRULE:FREQ=DAILY;COUNT=5"])])
        // An ordinary occurrence.
        var found = try #require(try await app.invitation())
        #expect(found.occurrence?.start == at(2) && found.occurrence?.isRecurring == true && found.myResponse == .accepted && found.standing == .current)
        let day = DateInterval(start: at(2), end: at(2, 5))
        #expect(try await app.store.occurrences(in: day, zone: .gmt).fetch() == [try #require(found.occurrence)])
        // An exception.
        try await app.put([event(.accepted, recurrence: ["RRULE:FREQ=DAILY;COUNT=5"]), exception(2, .declined, sequence: 2)])
        found = try #require(try await app.invitation())
        #expect(found.occurrence?.start == at(2, 3) && found.myResponse == .declined && found.standing == .outdated)
        #expect(try await app.store.occurrences(in: day, zone: .gmt).fetch() == [try #require(found.occurrence)])
        // Cancelled, and no longer in the series.
        try await app.put([event(recurrence: ["RRULE:FREQ=DAILY;COUNT=5"]), exception(2, status: .cancelled)])
        found = try #require(try await app.invitation())
        #expect(found.standing == .cancelled && found.occurrence == nil && found.calendar != nil && !found.canAnswer)
        try await app.put([event(recurrence: ["RRULE:FREQ=DAILY;COUNT=2"])])
        #expect(try await app.invitation()?.standing == .cancelled)
        // Invited to this occurrence only: the calendar has no series.
        try await app.put([exception(2)])
        #expect(try await app.invitation()?.canAnswer == true)
    }

    @Test func aSeriesLeadsToItsNextOccurrence() async throws {
        let app = try await make()
        try await app.mail(ics("DTSTART:\(stamp(0))\r\nRRULE:FREQ=DAILY"))
        // The first occurrence is moved behind the second.
        var moved = exception(0); moved.time = time(1, 5)
        try await app.put([event(recurrence: ["RRULE:FREQ=DAILY"]), moved])
        let found = try #require(try await app.invitation())
        #expect(found.occurrence?.start == at(1) && found.canAnswer)
    }

    @Test func repliesAndCancellations() async throws {
        let app = try await make()
        try await app.put([event(.accepted)])
        try await app.mail(ics("DTSTART:\(stamp(0))\r\nCOMMENT:Busy", method: "REPLY", guest: "ATTENDEE;PARTSTAT=DECLINED;CN=Bob:mailto:bob@example.com"))
        var found = try #require(try await app.invitation())
        #expect(found.method == .reply && found.answers == [EventAttendee(email: "bob@example.com", name: "Bob", response: .declined, comment: "Busy")] && !found.canAnswer)
        try await app.mail(ics("DTSTART:\(stamp(0))", method: "CANCEL", sequence: 2))
        found = try #require(try await app.invitation())
        #expect(found.method == .cancel && found.event.status == .cancelled && found.standing == .calendarIsBehind && !found.canAnswer)
    }

    @Test func calendarsOfOtherAccountsAreNotLookedAt() async throws {
        let app = try await make()
        let other = try await app.store.openAccount(kind: "test", email: "other@example.com")
        try await app.store.saveCalendars([RemoteCalendar(id: .init("main"), name: "Main", isPrimary: true, canEdit: true)], account: other)
        try await app.store.apply(fetched: [event()], to: try await app.store.calendarsToSync(of: other)[0].id)
        try await app.mail(ics("DTSTART:\(stamp(0))"))
        #expect(try await app.invitation()?.standing == .notInCalendar)
    }

    @Test func unansweredEventsAreCounted() async throws {
        let app = try await make()
        func count() async throws -> Int { try await app.store.unansweredInvitationCount().fetch() }
        #expect(try await count() == 0)
        try await app.put([event()])
        #expect(try await count() == 1)
        try await app.put([event(.accepted)])
        #expect(try await count() == 0)
        // A series counts once, with its exceptions.
        try await app.put([event(recurrence: ["RRULE:FREQ=DAILY"]), exception(1), exception(2)])
        #expect(try await count() == 1)
        try await app.put([event(.accepted, recurrence: ["RRULE:FREQ=DAILY"]), exception(2)])
        #expect(try await count() == 1)
        // What is over does not count.
        var past = event(); past.time = .timed(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 1), timeZone: nil)
        try await app.put([past])
        #expect(try await count() == 0)
        past.recurrence = ["RRULE:FREQ=DAILY;COUNT=3"]
        try await app.put([past])
        #expect(try await count() == 0)
        past.recurrence = ["RRULE:FREQ=DAILY"]
        try await app.put([past])
        #expect(try await count() == 1)
        try await app.store.setCalendarVisible(app.calendar, false)
        #expect(try await count() == 0)

        // In someone else's calendar it is they who have to answer.
        try await app.store.saveCalendars([RemoteCalendar(id: .init("shared"), name: "Shared", canEdit: true)], account: app.box.account)
        let shared = try await app.store.calendarsToSync(of: app.box.account)[0].id
        try await app.store.apply(fetched: [event(email: "carol@example.com")], to: shared)
        #expect(try await count() == 0)
        try await app.store.apply(fetched: [event()], to: shared)
        #expect(try await count() == 1)
    }
}

private extension OccurrenceKey {
    /// `20900102T090000Z`.
    var basicForm: String {
        guard case let .instant(date) = self else { return "" }
        let text: String = date.formatted(.iso8601)
        return text.filter { !"-:".contains($0) }
    }
}
