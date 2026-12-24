import Foundation
import Testing
@testable import ZestCore

struct ICalendarTests {
    private let berlin = TimeZone(identifier: "Europe/Berlin")!
    private func instant(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }
    private func parse(_ text: String, newline: String = "\r\n") -> ICalendar? {
        ICalendar(parsing: text.replacingOccurrences(of: "\n", with: newline), floatingZone: berlin)
    }
    /// One event with these lines.
    private func event(_ lines: String, before: String = "") -> RemoteEvent? {
        parse("BEGIN:VCALENDAR\n\(before)BEGIN:VEVENT\nUID:u\n\(lines)\nEND:VEVENT\nEND:VCALENDAR")?.events.first
    }

    @Test(arguments: ["\r\n", "\n", "\r"]) func anInvitationWithUTCTimes(newline: String) throws {
        let calendar = try #require(parse("""
            BEGIN:VCALENDAR
            PRODID:-//Example//Calendar//EN
            VERSION:2.0
            CALSCALE:GREGORIAN
            METHOD:REQUEST
            BEGIN:VEVENT
            DTSTART:20261222T090000Z
            DTEND:20261222T100000Z
            DTSTAMP:20261220T080000Z
            ORGANIZER;CN=Ann Example:mailto:ann@example.com
            UID:abc123@calendar.example
            ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=ACCEPTED;RSVP=TRUE
             ;CN=Ann Example;X-NUM-GUESTS=0:mailto:ann@example.com
            ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=OPT-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=
             TRUE;CN=me@example.com;X-NUM-GUESTS=0:MAILTO:Me@example.com
            ATTENDEE;CUTYPE=ROOM;PARTSTAT=TENTATIVE;CN="Room: Lisbon; 2nd floor":mailto:room@example.com
            X-GOOGLE-CONFERENCE:https://meet.google.com/abc-defg-hij
            DESCRIPTION:First line\\nSecond\\, with a comma\\; and \\\\ a slash
            LOCATION:Room Lisbon
            SEQUENCE:2
            STATUS:CONFIRMED
            SUMMARY:Pricing
              sync
            TRANSP:OPAQUE
            BEGIN:VALARM
            DESCRIPTION:Not this
            END:VALARM
            END:VEVENT
            END:VCALENDAR
            """, newline: newline))
        #expect(calendar.method == .request && calendar.repliesRequested == ["ann@example.com", "me@example.com"])
        let event = try #require(calendar.events.first)
        #expect(calendar.events.count == 1 && event.iCalUID == "abc123@calendar.example" && event.sequence == 2)
        #expect(event.time == .timed(start: instant("2026-12-22T09:00:00Z"), end: instant("2026-12-22T10:00:00Z"), timeZone: "UTC"))
        #expect(event.title == "Pricing sync" && event.location == "Room Lisbon")
        #expect(event.notes == "First line\nSecond, with a comma; and \\ a slash")
        #expect(event.organizer == EmailAddress(name: "Ann Example", email: "ann@example.com"))
        #expect(event.attendees == [
            EventAttendee(email: "ann@example.com", name: "Ann Example", response: .accepted, isOrganizer: true),
            EventAttendee(email: "Me@example.com", isOptional: true),
            EventAttendee(email: "room@example.com", name: "Room: Lisbon; 2nd floor", response: .tentative, isResource: true),
        ])
        #expect(event.conferenceURL == "https://meet.google.com/abc-defg-hij" && event.status == .confirmed && !event.isTransparent)
        #expect(event.updatedAt == instant("2026-12-20T08:00:00Z"))
    }

    private let windowsZone = """
        BEGIN:VTIMEZONE
        TZID:%@
        BEGIN:STANDARD
        DTSTART:16010101T020000
        TZOFFSETFROM:-0400
        TZOFFSETTO:-0500
        RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=1SU;BYMONTH=11
        END:STANDARD
        BEGIN:DAYLIGHT
        DTSTART:16010101T020000
        TZOFFSETFROM:-0500
        TZOFFSETTO:-0400
        RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=2SU;BYMONTH=3
        END:DAYLIGHT
        END:VTIMEZONE

        """

    @Test func windowsZonesAndAMeetingLinkInTheText() throws {
        let event = try #require(event("""
            SUMMARY;LANGUAGE=en-US:Quarterly review
            DTSTART;TZID=Eastern Standard Time:20260706T100000
            DTEND;TZID="Eastern Standard Time":20260706T103000
            LOCATION;LANGUAGE=en-US:Online
            DESCRIPTION;LANGUAGE=en-US:Join: <https://teams.microsoft.com/l/meetup-join/19%3aabc/0?context=x>\\nMore: https://example.com/a
            X-ALT-DESC;FMTTYPE=text/html:<b>not this</b>
            ATTENDEE;CN='Me';PARTSTAT=NEEDS-ACTION:invalid
            """, before: windowsZone.replacingOccurrences(of: "%@", with: "Eastern Standard Time")))
        #expect(event.time == .timed(start: instant("2026-07-06T14:00:00Z"), end: instant("2026-07-06T14:30:00Z"), timeZone: "America/New_York"))
        #expect(event.conferenceURL == "https://teams.microsoft.com/l/meetup-join/19%3aabc/0?context=x")
        #expect(event.notes?.contains("More:") == true && event.attendees.isEmpty && event.sequence == 0)
    }

    @Test(arguments: [("20260706T100000", "2026-07-06T14:00:00Z"), ("20261222T100000", "2026-12-22T15:00:00Z"), ("20260115T100000", "2026-01-15T15:00:00Z"),
                      ("20260308T010000", "2026-03-08T06:00:00Z"), ("20260308T030000", "2026-03-08T07:00:00Z"), ("20261101T030000", "2026-11-01T08:00:00Z")])
    func aZoneOnlyTheSenderKnowsIsComputedFromItsDescription(local: String, utc: String) throws {
        let event = try #require(event("DTSTART;TZID=Customized Time Zone:\(local)\nDURATION:PT1H30M",
                                       before: windowsZone.replacingOccurrences(of: "%@", with: "Customized Time Zone")))
        #expect(event.time == .timed(start: instant(utc), end: instant(utc).addingTimeInterval(5400), timeZone: nil))
    }

    @Test func theLastSundayOfAMonthStartsAnOffset() throws {
        let zone = """
            BEGIN:VTIMEZONE
            TZID:Mine
            BEGIN:DAYLIGHT
            DTSTART:19810329T020000
            TZOFFSETTO:+0200
            RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU
            END:DAYLIGHT
            BEGIN:STANDARD
            DTSTART:19961027T030000
            TZOFFSETTO:+0100
            RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU
            END:STANDARD
            END:VTIMEZONE

            """
        for (local, utc) in [("20260328T120000", "2026-03-28T11:00:00Z"), ("20260330T120000", "2026-03-30T10:00:00Z"),
                             ("20261024T120000", "2026-10-24T10:00:00Z"), ("20261026T120000", "2026-10-26T11:00:00Z")] {
            #expect(try #require(event("DTSTART;TZID=Mine:\(local)", before: zone)).time.key == .instant(instant(utc)), "\(local)")
        }
    }

    @Test func zoneNames() {
        for (name, expected) in [("Europe/Berlin", "Europe/Berlin"), ("/vendor.example/2024a/Europe/Berlin", "Europe/Berlin"),
                                 ("W. Europe Standard Time", "Europe/Berlin"), ("\"tzone://Microsoft/Utc\"", "UTC"), ("Nowhere", "Europe/Berlin")] {
            let event = event("DTSTART;TZID=\(name):20261222T100000")
            #expect(event?.time == .timed(start: instant(expected == "UTC" ? "2026-12-22T10:00:00Z" : "2026-12-22T09:00:00Z"),
                                          end: instant(expected == "UTC" ? "2026-12-22T10:00:00Z" : "2026-12-22T09:00:00Z"), timeZone: expected), "\(name)")
        }
    }

    @Test func everyWindowsNameLeadsToAZoneOfTheSystem() {
        for name in ["Pacific Standard Time", "India Standard Time", "FLE Standard Time", "Greenland Standard Time", "Qyzylorda Standard Time", "UTC-11", "UTC+13"] {
            #expect(WindowsTimeZones.identifier(name).flatMap(TimeZone.init(identifier:)) != nil, "\(name)")
        }
    }

    /// The zone by its IANA name, and a floating time.
    @Test func aRecurringEventWithAnException() throws {
        let calendar = try #require(parse("""
            BEGIN:VCALENDAR
            METHOD:REQUEST
            BEGIN:VEVENT
            UID:S-1
            SUMMARY:Standup
            DTSTART;TZID=Europe/Berlin:20261221T093000
            DTEND;TZID=Europe/Berlin:20261221T094500
            RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE;UNTIL=20270131T225959Z
            EXDATE;TZID=W. Europe Standard Time:20261228T093000,20261229T093000
            RDATE;VALUE=PERIOD:20261224T100000Z/PT1H
            SEQUENCE:1
            END:VEVENT
            BEGIN:VEVENT
            UID:S-1
            SUMMARY:Standup, later
            RECURRENCE-ID;TZID=Europe/Berlin:20261222T093000
            DTSTART;TZID=Europe/Berlin:20261222T113000
            DTEND;TZID=Europe/Berlin:20261222T114500
            SEQUENCE:3
            END:VEVENT
            END:VCALENDAR
            """))
        #expect(calendar.events.map(\.title) == ["Standup", "Standup, later"])
        let master = calendar.events[0], exception = calendar.events[1]
        #expect(master.recurrence == ["RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE;UNTIL=20270131T225959Z", "EXDATE:20261228T083000Z,20261229T083000Z", "RDATE:20261224T100000Z"])
        #expect(exception.masterID == master.id && exception.originalStart == .instant(instant("2026-12-22T08:30:00Z")) && exception.id != master.id)
        #expect(exception.iCalUID == "S-1" && exception.sequence == 3)
        let window = DateInterval(start: instant("2026-12-21T00:00:00Z"), end: instant("2027-01-01T00:00:00Z"))
        #expect(Recurrence.occurrences(of: master.time, lines: master.recurrence, overlapping: window, displayZone: berlin).count == 5)
        #expect(event("DTSTART:20261222T100000")?.time.key == .instant(instant("2026-12-22T09:00:00Z")))
    }

    @Test func allDayEvents() throws {
        let day = CalendarDay(year: 2026, month: 12, day: 24)
        #expect(event("DTSTART;VALUE=DATE:20261224\nDTEND;VALUE=DATE:20261226")?.time == .allDay(start: day, end: day.adding(days: 2)))
        #expect(event("DTSTART;VALUE=DATE:20261224")?.time == .allDay(start: day, end: day.adding(days: 1)))
        #expect(event("DTSTART;VALUE=DATE:20261224\nDURATION:P1W")?.time == .allDay(start: day, end: day.adding(days: 7)))
        #expect(event("DTSTART;VALUE=DATE:20261224\nRRULE:FREQ=DAILY\nEXDATE;VALUE=DATE:20261225")?.recurrence == ["RRULE:FREQ=DAILY", "EXDATE;VALUE=DATE:20261225"])
    }

    @Test func cancellationsAndReplies() throws {
        let cancelled = try #require(parse("""
            BEGIN:VCALENDAR
            METHOD:CANCEL
            BEGIN:VEVENT
            UID:u
            RECURRENCE-ID:20261222T090000Z
            SEQUENCE:4
            END:VEVENT
            END:VCALENDAR
            """))
        #expect(cancelled.method == .cancel && cancelled.events[0].status == .cancelled && cancelled.events[0].originalStart == .instant(instant("2026-12-22T09:00:00Z")))

        let reply = try #require(parse("""
            BEGIN:VCALENDAR
            METHOD:REPLY
            BEGIN:VEVENT
            UID:u
            DTSTART:20261222T090000Z
            COMMENT:Sorry\\, on holiday
            ATTENDEE;PARTSTAT=DECLINED;CN=Bob:mailto:bob@example.com
            END:VEVENT
            END:VCALENDAR
            """))
        #expect(reply.method == .reply && reply.events[0].attendees == [EventAttendee(email: "bob@example.com", name: "Bob", response: .declined, comment: "Sorry, on holiday")])
        #expect(parse("BEGIN:VCALENDAR\nMETHOD:counter\nBEGIN:VEVENT\nUID:u\nDTSTART:20261222T090000Z\nEND:VEVENT")?.method == .counter)
        #expect(parse("BEGIN:VCALENDAR\nMETHOD:REFRESH\nBEGIN:VEVENT\nUID:u\nDTSTART:20261222T090000Z\nEND:VEVENT")?.method == .other)
        #expect(parse("BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\nDTSTART:20261222T090000Z")?.method == .publish)
    }

    @Test func meetingLinks() {
        for (text, link) in [("https://example.zoom.us/j/123?pwd=x.", "https://example.zoom.us/j/123?pwd=x"), ("see https://zoom.us/pricing", nil),
                             ("https://zoom.us.example.com/j/1", nil), ("(https://meet.google.com/abc)", "https://meet.google.com/abc"), ("https://", nil)] {
            #expect(event("DTSTART:20261222T090000Z\nLOCATION:\(text)")?.conferenceURL == link, "\(text)")
        }
    }

    @Test func junkIsSurvived() {
        for text in ["", "hello", "BEGIN:VCALENDAR", "END:VCALENDAR", "BEGIN:VCALENDAR\nBEGIN:VEVENT\nEND:VEVENT\nEND:VCALENDAR", "\"", ":", ";;;:", "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:u\nDTSTART:never",
                     "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:\nDTSTART:20261222T090000Z", String(repeating: "BEGIN:VEVENT\n", count: 50_000)] {
            #expect(parse(text) == nil)
        }
        // The broken event is left out, the other one stays.
        #expect(parse("BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:a\nDTSTART:x\nEND:VEVENT\nnonsense\nEND:VTODO\nBEGIN:VEVENT\nUID:b\nDTSTART:20261222T090000Z\nSUMMARY\nEND:VEVENT")?.events.map(\.iCalUID) == ["b"])
        for line in ["DURATION:P99999999999999999999D", "DURATION:-PT5M", "DTEND:20001222T090000Z", "RRULE:FREQ=DAILY;INTERVAL=9223372036854775807", "SEQUENCE:99999999999999999999",
                     "DTSTART;TZID=:20261222T090000", "EXDATE:,,,"] {
            let event = event("DTSTART:20261222T090000Z\n\(line)")
            #expect(event != nil)
            guard let event else { continue }
            let window = DateInterval(start: instant("2027-12-21T00:00:00Z"), duration: 86_400)
            _ = Recurrence.occurrences(of: event.time, lines: event.recurrence, overlapping: window, displayZone: berlin)
        }
        // A valid invitation cut or damaged anywhere must not crash.
        let whole = "BEGIN:VCALENDAR\nMETHOD:REQUEST\n" + windowsZone + "BEGIN:VEVENT\nUID:u\nDTSTART;TZID=%@:20261222T090000\nRRULE:FREQ=DAILY;COUNT=3\nATTENDEE;CN=\"A\":mailto:a@example.com\nEND:VEVENT\nEND:VCALENDAR"
        for length in 0..<whole.count {
            _ = parse(String(whole.prefix(length)))
            _ = parse(String(whole.prefix(length)) + String(whole.dropFirst(length + 1)))
        }
    }
}
