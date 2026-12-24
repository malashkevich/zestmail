import Foundation

/// The moments offered for "later": snoozing a conversation, sending a message, a reminder.
public struct LaterTimes: Sendable {
    public struct Preset: Identifiable, Hashable, Sendable {
        public enum Kind: String, Sendable { case hour, today, tomorrow, weekend, week }
        public var kind: Kind
        public var date: Date
        public var id: Kind { kind }
        public init(kind: Kind, date: Date) { self.kind = kind; self.date = date }
    }

    public static let defaultMorningHour = 8

    var calendar: Calendar
    var morningHour: Int
    var weekendDay: Int

    /// - Parameters:
    ///   - calendar: gives the time zone and the first day of the week.
    ///   - weekendDay: 1 is Sunday, 7 is Saturday, as in `Calendar`.
    public init(calendar: Calendar, morningHour: Int = Self.defaultMorningHour, weekendDay: Int = 7) {
        self.calendar = calendar; self.morningHour = morningHour; self.weekendDay = weekendDay
    }

    /// For a conversation: later today (in about three hours, while the evening lasts), tomorrow morning, the weekend, the
    /// first morning of the next week.
    public func snooze(now: Date) -> [Preset] {
        var presets: [Preset] = []
        if let today = laterToday(now) { presets.append(Preset(kind: .today, date: today)) }
        return presets + days(now, hasWeekend: true)
    }

    /// For a message: in an hour, tomorrow morning, the first morning of the next week.
    public func send(now: Date) -> [Preset] {
        [Preset(kind: .hour, date: roundedUp(now.addingTimeInterval(3600), minutes: 5))] + days(now, hasWeekend: false)
    }

    /// The same hour in so many days.
    public func after(days: Int, now: Date) -> Date {
        calendar.date(byAdding: .day, value: days, to: now) ?? now.addingTimeInterval(Double(days) * 86400)
    }

    /// Reads "tomorrow at 3pm" or «в пятницу утром». A day without an hour means its morning. nil if no time is named or it
    /// has passed.
    public func parse(_ text: String, now: Date) -> Date? {
        guard let result = QuickAdd.parse(text, now: now, calendar: calendar, defaultDuration: 0),
              result.hasExplicitDate || result.hasExplicitTime else { return nil }
        let date: Date? = switch result.time {
        case let .timed(start, _, _): start
        case let .allDay(start, _): calendar.date(from: DateComponents(year: start.year, month: start.month, day: start.day)).flatMap(morning)
        }
        return date.flatMap { $0 > now ? $0 : nil }
    }

    private func days(_ now: Date, hasWeekend: Bool) -> [Preset] {
        var presets: [Preset] = []
        // After midnight "tomorrow morning" is still the next day by the calendar, as everywhere else.
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now).flatMap(morning)
        if let tomorrow { presets.append(Preset(kind: .tomorrow, date: tomorrow)) }
        if hasWeekend, let day = next(weekendDay, after: now), day != tomorrow { presets.append(Preset(kind: .weekend, date: day)) }
        if let day = next(calendar.firstWeekday, after: now), day != tomorrow, !presets.contains(where: { $0.date == day }) {
            presets.append(Preset(kind: .week, date: day))
        }
        return presets
    }

    private func morning(of day: Date) -> Date? { calendar.date(bySettingHour: morningHour, minute: 0, second: 0, of: day) }

    /// The morning of the nearest such weekday that is not today.
    private func next(_ weekday: Int, after now: Date) -> Date? {
        let distance = (weekday - calendar.component(.weekday, from: now) + 7) % 7
        return calendar.date(byAdding: .day, value: distance == 0 ? 7 : distance, to: now).flatMap(morning)
    }

    private func laterToday(_ now: Date) -> Date? {
        let date = roundedUp(now.addingTimeInterval(3 * 3600), minutes: 60)
        guard calendar.isDate(date, inSameDayAs: now), calendar.component(.hour, from: date) <= 21 else { return nil }
        return date
    }

    private func roundedUp(_ date: Date, minutes: Int) -> Date {
        let parts = calendar.dateComponents([.minute, .second, .nanosecond], from: date)
        let seconds = Double((parts.minute ?? 0) * 60 + (parts.second ?? 0)) + Double(parts.nanosecond ?? 0) / 1e9
        let step = Double(minutes * 60), rest = seconds.truncatingRemainder(dividingBy: step)
        return rest < 0.001 ? date : date.addingTimeInterval(step - rest)
    }
}
