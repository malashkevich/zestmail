import Foundation
import Testing
@testable import ZestCore

struct LaterTimesTests {
    private func calendar(_ zone: String = "Europe/Berlin", firstWeekday: Int = 2) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        calendar.firstWeekday = firstWeekday
        return calendar
    }
    private func date(_ text: String, _ calendar: Calendar) -> Date {
        let formatter = DateFormatter()
        formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    @Test func snoozePresets() {
        let c = calendar(), times = LaterTimes(calendar: c, morningHour: 8, weekendDay: 7)
        // A Wednesday.
        let presets = times.snooze(now: date("2026-12-09 10:20", c))
        #expect(presets.map(\.kind) == [.today, .tomorrow, .weekend, .week])
        #expect(presets.map(\.date) == ["2026-12-09 14:00", "2026-12-10 08:00", "2026-12-12 08:00", "2026-12-14 08:00"].map { date($0, c) })
        // In the evening there is no "later today"; on Friday "tomorrow" is the weekend, on Sunday it is the next week.
        #expect(times.snooze(now: date("2026-12-11 20:00", c)).map(\.kind) == [.tomorrow, .week])
        #expect(times.snooze(now: date("2026-12-13 20:00", c)).map(\.kind) == [.tomorrow, .weekend])
        // The week may start on Sunday, and the hour is a setting.
        let other = LaterTimes(calendar: calendar(firstWeekday: 1), morningHour: 10, weekendDay: 1)
        #expect(other.snooze(now: date("2026-12-09 22:00", c)).map(\.date) == ["2026-12-10 10:00", "2026-12-13 10:00"].map { date($0, c) })
    }

    @Test func morningStaysMorningWhenTheClockChanges() {
        // In Berlin the clock went forward in the night to 29 March 2026.
        let c = calendar(), times = LaterTimes(calendar: c, morningHour: 8)
        let tomorrow = times.snooze(now: date("2026-03-28 12:00", c)).first { $0.kind == .tomorrow }
        #expect(tomorrow?.date == date("2026-03-29 08:00", c))
        #expect(tomorrow?.date.timeIntervalSince(date("2026-03-28 08:00", c)) == 82_800.0)
    }

    @Test func sendPresets() {
        let c = calendar(), times = LaterTimes(calendar: c, morningHour: 8)
        let presets = times.send(now: date("2026-12-09 10:21", c))
        #expect(presets.map(\.kind) == [.hour, .tomorrow, .week])
        #expect(presets[0].date == date("2026-12-09 11:25", c))
    }

    @Test(arguments: [
        ("tomorrow", "2026-12-10 08:00"), ("tomorrow at 3pm", "2026-12-10 15:00"), ("завтра", "2026-12-10 08:00"),
        ("в пятницу в 15:30", "2026-12-11 15:30"), ("friday 9am", "2026-12-11 09:00"), ("18:00", "2026-12-09 18:00"),
    ]) func reads(_ text: String, _ expected: String) {
        let c = calendar(), times = LaterTimes(calendar: c, morningHour: 8)
        #expect(times.parse(text, now: date("2026-12-09 10:20", c)) == date(expected, c))
    }

    @Test func readsNothingElse() {
        let c = calendar(), times = LaterTimes(calendar: c, morningHour: 8), now = date("2026-12-09 10:20", c)
        for text in ["", "whenever", "today"] { #expect(times.parse(text, now: now) == nil, "\(text)") }
    }
}
