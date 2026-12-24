import Foundation
import Testing
@testable import ZestCore

struct AvailabilityTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        calendar.locale = Locale(identifier: "de_DE")
        return calendar
    }()

    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 12) -> Date {
        Self.calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }
    private func span(_ day: Int, _ from: Int, _ to: Int) -> DateInterval { DateInterval(start: at(day, from), end: at(day, to)) }

    private func finder(_ availability: [String: GuestAvailability], hours: WorkingHours = WorkingHours()) -> MeetingTimeFinder {
        MeetingTimeFinder(availability: availability, workingHours: hours, calendar: Self.calendar)
    }

    @Test func somethingNewStartsAtTheNextFullHourWhileThereIsWorkToday() {
        let hours = WorkingHours(start: 9, end: 18)
        #expect(hours.nextStart(after: at(22, 10, 20), in: Self.calendar) == at(22, 11))
        #expect(hours.nextStart(after: at(22, 16, 59), in: Self.calendar) == at(22, 17))
        #expect(hours.nextStart(after: at(22, 17, 5), in: Self.calendar) == at(23, 9))
        #expect(hours.nextStart(after: at(31, 23, 40), in: Self.calendar) == at(1, 9, month: 13))
        #expect(WorkingHours(start: 8, end: 24).nextStart(after: at(22, 23, 10), in: Self.calendar) == at(23, 8))
    }

    @Test func aSlotIsFreeWhenNobodyIsBusy() {
        let finder = finder(["maya@northwind.example": .busy([span(22, 10, 11)]), "jonas@northwind.example": .busy([]), "x@elsewhere.example": .unknown])
        #expect(finder.isFree(span(22, 9, 10)) && finder.isFree(span(22, 11, 12)))
        #expect(finder.busyGuests(during: DateInterval(start: at(22, 10, 30), end: at(22, 12))) == ["maya@northwind.example"])
        #expect(finder.unknownGuests == ["x@elsewhere.example"])
    }

    @Test func suggestionsSkipBusyTimeNightsAndWeekends() {
        // Thursday the 24th; the 26th and 27th are a weekend.
        let finder = finder(["maya@northwind.example": .busy([span(24, 9, 16)]),
                             "jonas@northwind.example": .busy([DateInterval(start: at(24, 15), end: at(24, 16, 10)), span(25, 0, 24 - 1)])])
        let found = finder.suggestions(in: DateInterval(start: at(24, 8), end: at(31, 0)), duration: 3600, count: 3)
        #expect(found.map(\.start) == [at(24, 16, 30), at(28, 9), at(28, 10)])
        #expect(found.allSatisfy { $0.duration == 3600 })
    }

    @Test func suggestionsStartInsideTheWindowAndFitIntoIt() {
        let found = finder([:]).suggestions(in: DateInterval(start: at(22, 14, 10), end: at(22, 16)), duration: 45 * 60, count: 5)
        #expect(found.map(\.start) == [at(22, 14, 30)])
        #expect(finder([:], hours: WorkingHours(start: 9, end: 10)).suggestions(in: DateInterval(start: at(21, 0), end: at(31, 0)), duration: 7200).isEmpty)
        #expect(finder([:]).suggestions(in: span(22, 9, 18), duration: 0).isEmpty)
    }

    @Test func workingHoursFollowTheClock() throws {
        // The clocks go forward on the 29th of March.
        let hours = WorkingHours(start: 9, end: 24)
        let day = try #require(hours.interval(on: at(29, 12, month: 3), in: Self.calendar))
        #expect(day.start == at(29, 9, month: 3) && day.end == at(30, 0, month: 3))
        #expect(WorkingHours(start: 20, end: 3) == WorkingHours(start: 20, end: 21) && WorkingHours(start: -1, end: 99) == WorkingHours(start: 0, end: 24))
    }

    @Test func remindersOfAnEventAndOfItsCalendar() {
        #expect(EventReminders.calendarDefault.minutes(default: [10], isAllDay: false) == [10])
        #expect(EventReminders.calendarDefault.minutes(default: [10], isAllDay: true).isEmpty)
        #expect(EventReminders.custom([900]).minutes(default: [10], isAllDay: true) == [900])
        #expect(EventReminders.off.minutes(default: [10], isAllDay: false).isEmpty)
        #expect(EventReminders.custom([30, 5, 30, -1, 50_000]).normalized == .custom([5, 30]))
        #expect(EventReminders.custom([6, 5, 4, 3, 2, 1]).normalized == .custom([1, 2, 3, 4, 5]))
    }

    @Test func theDemoPeopleHaveBusyWeeks() async throws {
        let backend = FakeCalendarBackend.demo(owner: .init(email: "me@example.com"), now: at(23, 12), zone: Self.calendar.timeZone)
        let found = try await backend.busyTimes(of: ["Maya@northwind.example", "nobody@example.com"], in: span(22, 0, 12))
        #expect(found == ["Maya@northwind.example": .busy([span(22, 9, 10), span(22, 11, 12)]), "nobody@example.com": .unknown])
        await backend.setAvailability(["nobody@example.com": .busy([span(22, 8, 20)])])
        #expect(try await backend.busyTimes(of: ["nobody@example.com"], in: span(22, 9, 10)) == ["nobody@example.com": .busy([span(22, 9, 10)])])
    }
}
