import Foundation
import Testing
@testable import ZestCore

struct RecurrenceTests {
    let berlin = TimeZone(identifier: "Europe/Berlin")!

    private func date(_ text: String, _ zone: TimeZone? = nil) -> Date { ICalDate.instant(text, zone: zone ?? berlin)! }

    private func starts(_ first: String, _ lines: [String], from: String, to: String) -> [String] {
        let format = Date.ISO8601FormatStyle(timeZone: berlin).year().month().day().time(includingFractionalSeconds: false)
        return Recurrence.starts(first: date(first), lines: lines, zone: berlin, from: date(from), to: date(to))
            .map { String($0.formatted(format).dropLast(3)) }
    }

    @Test func parsesARule() {
        let rule = RecurrenceRule(parsing: "RRULE:FREQ=MONTHLY;INTERVAL=2;BYDAY=-1FR,2MO;COUNT=5;WKST=SU")
        #expect(rule?.frequency == .monthly)
        #expect(rule?.interval == 2)
        #expect(rule?.count == 5)
        #expect(rule?.weekStart == 1)
        #expect(rule?.byDay == [.init(ordinal: -1, weekday: 6), .init(ordinal: 2, weekday: 2)])
        #expect(RecurrenceRule(parsing: "FREQ=YEARLY;UNTIL=20270101")?.until == .day(CalendarDay(year: 2027, month: 1, day: 1)))
        #expect(RecurrenceRule(parsing: "FREQ=HOURLY") == nil)
        #expect(RecurrenceRule(parsing: "FREQ=DAILY;BYHOUR=9,10") == nil)
    }

    @Test func dailyKeepsTheLocalTimeAcrossAClockChange() {
        // Clocks in Berlin go forward on 28 March 2027.
        #expect(starts("20270326T100000", ["RRULE:FREQ=DAILY"], from: "20270327T000000", to: "20270330T000000")
            == ["2027-03-27T10:00", "2027-03-28T10:00", "2027-03-29T10:00"])
    }

    @Test func weeklyOnSeveralDaysWithAnInterval() {
        #expect(starts("20261201T090000", ["RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH"], from: "20261201T000000", to: "20261231T000000")
            == ["2026-12-01T09:00", "2026-12-03T09:00", "2026-12-15T09:00", "2026-12-17T09:00", "2026-12-29T09:00"])
    }

    @Test func countIncludesTheFirstEventAndStopsTheSeries() {
        #expect(starts("20261201T090000", ["RRULE:FREQ=DAILY;COUNT=3"], from: "20261101T000000", to: "20270101T000000")
            == ["2026-12-01T09:00", "2026-12-02T09:00", "2026-12-03T09:00"])
        // A window after the end of the series is empty, however far the counting has to go.
        #expect(starts("20200101T090000", ["RRULE:FREQ=DAILY;COUNT=3"], from: "20261101T000000", to: "20270101T000000") == [])
    }

    @Test func untilIsInclusive() {
        #expect(starts("20261201T090000", ["RRULE:FREQ=DAILY;UNTIL=20261203"], from: "20261101T000000", to: "20270101T000000").count == 3)
        #expect(starts("20261201T090000", ["RRULE:FREQ=DAILY;UNTIL=20261203T080000Z"], from: "20261101T000000", to: "20270101T000000").count == 3)
        #expect(starts("20261201T090000", ["RRULE:FREQ=DAILY;UNTIL=20261203T075959Z"], from: "20261101T000000", to: "20270101T000000").count == 2)
    }

    @Test func monthlyByDayOfMonthSkipsShortMonths() {
        #expect(starts("20270131T120000", ["RRULE:FREQ=MONTHLY"], from: "20270101T000000", to: "20270601T000000")
            == ["2027-01-31T12:00", "2027-03-31T12:00", "2027-05-31T12:00"])
        #expect(starts("20270131T120000", ["RRULE:FREQ=MONTHLY;BYMONTHDAY=-1"], from: "20270201T000000", to: "20270501T000000")
            == ["2027-02-28T12:00", "2027-03-31T12:00", "2027-04-30T12:00"])
    }

    @Test func monthlyByWeekday() {
        // The second Tuesday, and the last Friday.
        #expect(starts("20270112T100000", ["RRULE:FREQ=MONTHLY;BYDAY=2TU"], from: "20270101T000000", to: "20270401T000000")
            == ["2027-01-12T10:00", "2027-02-09T10:00", "2027-03-09T10:00"])
        #expect(starts("20270129T100000", ["RRULE:FREQ=MONTHLY;BYDAY=-1FR"], from: "20270201T000000", to: "20270401T000000")
            == ["2027-02-26T10:00", "2027-03-26T10:00"])
        // The last working day of the month.
        #expect(starts("20270129T100000", ["RRULE:FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1"], from: "20270201T000000", to: "20270601T000000")
            == ["2027-02-26T10:00", "2027-03-31T10:00", "2027-04-30T10:00", "2027-05-31T10:00"])
    }

    @Test func yearly() {
        #expect(starts("20240229T080000", ["RRULE:FREQ=YEARLY"], from: "20250101T000000", to: "20290101T000000") == ["2028-02-29T08:00"])
        #expect(starts("20261126T180000", ["RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=4TH"], from: "20270101T000000", to: "20290101T000000")
            == ["2027-11-25T18:00", "2028-11-23T18:00"])
    }

    @Test func excludedAndAddedDates() {
        let lines = ["RRULE:FREQ=DAILY", "EXDATE;TZID=Europe/Berlin:20261202T090000", "EXDATE:20261203T080000Z",
                     "RDATE;TZID=Europe/Berlin:20261202T150000"]
        #expect(starts("20261201T090000", lines, from: "20261201T000000", to: "20261205T000000")
            == ["2026-12-01T09:00", "2026-12-02T15:00", "2026-12-04T09:00"])
    }

    @Test func aFarWindowIsReachedWithoutWalkingTheWholeSeries() {
        #expect(starts("19900101T090000", ["RRULE:FREQ=DAILY"], from: "20261223T000000", to: "20261224T000000") == ["2026-12-23T09:00"])
        #expect(starts("19900101T090000", ["RRULE:FREQ=WEEKLY;INTERVAL=3"], from: "20261201T000000", to: "20270101T000000")
            == ["2026-12-21T09:00"])
    }

    @Test func occurrencesOverlapTheWindow() {
        let window = DateInterval(start: date("20261223T000000"), end: date("20261224T000000"))
        // Started the evening before and runs past midnight.
        let late = EventTime.timed(start: date("20261201T230000"), end: date("20261202T010000"), timeZone: "Europe/Berlin")
        let found = Recurrence.occurrences(of: late, lines: ["RRULE:FREQ=DAILY"], overlapping: window, displayZone: berlin)
        #expect(found.map(\.key) == [.instant(date("20261222T230000")), .instant(date("20261223T230000"))])
        // A single event outside the window.
        #expect(Recurrence.occurrences(of: late, lines: [], overlapping: window, displayZone: berlin).isEmpty)
    }

    @Test func allDaySeriesFollowTheViewersMidnight() {
        let day = CalendarDay(year: 2026, month: 12, day: 21)
        let time = EventTime.allDay(start: day, end: day.adding(days: 2))
        let window = DateInterval(start: date("20261229T000000"), end: date("20261230T000000"))
        let found = Recurrence.occurrences(of: time, lines: ["RRULE:FREQ=WEEKLY"], overlapping: window, displayZone: berlin)
        #expect(found == [.allDay(start: CalendarDay(year: 2026, month: 12, day: 28), end: CalendarDay(year: 2026, month: 12, day: 30))])
        let next = DateInterval(start: date("20261230T000000"), end: date("20261231T000000"))
        #expect(Recurrence.occurrences(of: time, lines: ["RRULE:FREQ=WEEKLY"], overlapping: next, displayZone: berlin).isEmpty)
    }

    @Test func calendarDays() {
        #expect(CalendarDay(iso: "2026-12-23") == CalendarDay(year: 2026, month: 12, day: 23))
        #expect(CalendarDay(iso: "20261223")?.iso == "2026-12-23")
        #expect(CalendarDay(iso: "2026-13-01") == nil)
        #expect(CalendarDay(year: 2026, month: 12, day: 31).adding(days: 1) == CalendarDay(year: 2027, month: 1, day: 1))
        #expect(CalendarDay(date("20261223T003000"), in: .gmt) == CalendarDay(year: 2026, month: 12, day: 22))
    }
}
