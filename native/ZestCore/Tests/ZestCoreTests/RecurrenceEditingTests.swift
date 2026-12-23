import Foundation
import Testing
@testable import ZestCore

struct RecurrenceEditingTests {
    private let zone = TimeZone(identifier: "Europe/Berlin")!

    private func at(_ month: Int, _ day: Int, _ hour: Int, minutes: Int = 60) -> EventTime {
        let start = CalendarDay.calendar(zone).date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
        return .timed(start: start, end: start.addingTimeInterval(TimeInterval(minutes * 60)), timeZone: zone.identifier)
    }

    private func shifted(_ rule: String, _ series: EventTime, from: EventTime, to: EventTime) throws -> [String] {
        try RecurrenceEditing.shifted([rule], series: series, by: SeriesShift(series: series, from: from, to: to))
    }

    @Test func aSeriesIsEndedAndContinued() {
        let lines = ["RRULE:FREQ=WEEKLY;COUNT=10;BYDAY=MO,WE", "EXDATE;TZID=Europe/Berlin:20261209T100000,20261216T100000"]
        let series = at(12, 7, 10)
        #expect(RecurrenceEditing.ended(lines, series: series, before: at(12, 14, 10).key)
            == ["RRULE:FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20261214T085959Z", "EXDATE:20261209T090000Z"])
        #expect(RecurrenceEditing.continued(lines, series: series, from: at(12, 14, 10).key)
            == ["RRULE:FREQ=WEEKLY;COUNT=8;BYDAY=MO,WE", "EXDATE:20261216T090000Z"])
        let day = CalendarDay(year: 2026, month: 12, day: 7)
        #expect(RecurrenceEditing.ended(["RRULE:FREQ=DAILY"], series: .allDay(start: day, end: day.adding(days: 1)), before: .day(day.adding(days: 3)))
            == ["RRULE:FREQ=DAILY;UNTIL=20261209"])
    }

    @Test func movingASeriesKeepsItsLastOccurrence() throws {
        // The end lies just before an occurrence that is not in the series, and exactly on one that is.
        for until in ["20261211T085959Z", "20261210T090000Z", "20261210T225959Z"] {
            #expect(try shifted("RRULE:FREQ=DAILY;UNTIL=\(until)", at(12, 7, 10), from: at(12, 8, 10), to: at(12, 8, 15))
                == ["RRULE:FREQ=DAILY;UNTIL=20261210T140000Z"])
        }
        let day = CalendarDay(year: 2026, month: 12, day: 8)
        #expect(try shifted("RRULE:FREQ=DAILY;UNTIL=20261210T090000Z", at(12, 7, 10), from: at(12, 8, 10), to: .allDay(start: day, end: day.adding(days: 1)))
            == ["RRULE:FREQ=DAILY;UNTIL=20261210"])
    }

    @Test func movingASeriesToAnotherDayTurnsItsWeekdays() throws {
        #expect(try shifted("RRULE:FREQ=WEEKLY;BYDAY=MO,SA", at(12, 7, 10), from: at(12, 14, 10), to: at(12, 15, 10)) == ["RRULE:FREQ=WEEKLY;BYDAY=TU,SU"])
        #expect(try shifted("RRULE:FREQ=MONTHLY", at(12, 7, 10), from: at(12, 7, 10), to: at(12, 8, 10)) == ["RRULE:FREQ=MONTHLY"])
        #expect(throws: CalendarEditError.seriesDayIsFixed) {
            try shifted("RRULE:FREQ=MONTHLY;BYDAY=1MO", at(12, 7, 10), from: at(12, 7, 10), to: at(12, 8, 10))
        }
        #expect(try shifted("RRULE:FREQ=MONTHLY;BYDAY=1MO", at(12, 7, 10), from: at(12, 7, 10), to: at(12, 7, 11)) == ["RRULE:FREQ=MONTHLY;BYDAY=1MO"])
    }

    @Test func theTimeOfDaySurvivesAClockChange() {
        // Moved in winter, applied to a series that began in summer.
        let shift = SeriesShift(series: at(7, 6, 10), from: at(12, 7, 10), to: at(12, 7, 11, minutes: 30))
        #expect(shift.time(at: at(7, 6, 10).key) == at(7, 6, 11, minutes: 30))
    }
}
