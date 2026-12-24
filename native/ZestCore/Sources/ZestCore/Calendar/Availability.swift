import Foundation

/// What the provider knows about a guest's time.
public enum GuestAvailability: Hashable, Sendable {
    /// The guest is busy during these spans and free for the rest of the time that was asked about.
    case busy([DateInterval])
    /// It can't be looked up: the guest does not share it, or is with another provider.
    case unknown
}

/// The hours of a day when meetings are welcome.
public struct WorkingHours: Hashable, Sendable, Codable {
    /// 0...23.
    public private(set) var start: Int
    /// `start + 1`...24.
    public private(set) var end: Int

    /// Impossible values are brought into range.
    public init(start: Int = 9, end: Int = 18) {
        self.start = min(max(0, start), 23)
        self.end = min(max(self.start + 1, end), 24)
    }

    /// The working part of the day that contains `date`. The hours are those on the clock, so a day when the clocks change
    /// is a different length. nil: the day has no such hours.
    public func interval(on date: Date, in calendar: Calendar) -> DateInterval? {
        let day = calendar.startOfDay(for: date)
        guard let from = calendar.date(bySettingHour: start, minute: 0, second: 0, of: day),
              let to = end == 24 ? calendar.date(byAdding: .day, value: 1, to: day) : calendar.date(bySettingHour: end, minute: 0, second: 0, of: day),
              from < to else { return nil }
        return DateInterval(start: from, end: to)
    }

    /// Where to put something new when nothing says when it should be: the next full hour, or the beginning of tomorrow's
    /// working hours once today's are over.
    public func nextStart(after now: Date, in calendar: Calendar) -> Date {
        let hour = calendar.nextDate(after: now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? now
        guard let today = interval(on: now, in: calendar), hour >= today.end,
              let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else { return hour }
        return interval(on: tomorrow, in: calendar)?.start ?? hour
    }
}

/// Finds time for a meeting. The owner's own events go in under their address, next to the guests'.
public struct MeetingTimeFinder: Sendable {
    /// By address, as `CalendarEngine.busyTimes(of:in:)` returns it.
    public var availability: [String: GuestAvailability]
    public var workingHours: WorkingHours
    /// Its time zone and weekend count.
    public var calendar: Calendar
    public var skipsWeekends: Bool

    public init(availability: [String: GuestAvailability], workingHours: WorkingHours = WorkingHours(), calendar: Calendar = .current,
                skipsWeekends: Bool = true) {
        self.availability = availability; self.workingHours = workingHours; self.calendar = calendar; self.skipsWeekends = skipsWeekends
    }

    /// Guests nobody can say anything about, sorted.
    public var unknownGuests: [String] { availability.filter { $0.value == .unknown }.keys.sorted() }

    /// Guests who are busy during a part of the slot, sorted. Meetings that only touch it do not count.
    public func busyGuests(during slot: DateInterval) -> [String] {
        availability.filter { entry in
            guard case let .busy(times) = entry.value else { return false }
            return times.contains { Self.overlap($0, slot) }
        }.keys.sorted()
    }

    /// Nobody is known to be busy. Says nothing about `unknownGuests`, and does not look at the working hours.
    public func isFree(_ slot: DateInterval) -> Bool { busyGuests(during: slot).isEmpty }

    /// The next slots within the working hours when nobody is known to be busy. They do not overlap one another.
    /// - Parameters:
    ///   - window: the slots lie inside it. Keep it within the days the availability was asked for: outside of them
    ///     everyone looks free.
    ///   - step: slots start at multiples of so many minutes from midnight.
    public func suggestions(in window: DateInterval, duration: TimeInterval, count: Int = 3, step: Int = 30) -> [DateInterval] {
        guard duration > 0, count > 0, step > 0 else { return [] }
        let busy = availability.values.flatMap { guest -> [DateInterval] in
            guard case let .busy(times) = guest else { return [] }
            return times.filter { Self.overlap($0, window) }
        }
        var found: [DateInterval] = []
        var day = calendar.startOfDay(for: window.start)
        while day < window.end, found.count < count {
            if !(skipsWeekends && calendar.isDateInWeekend(day)), let hours = workingHours.interval(on: day, in: calendar) {
                var start = aligned(max(hours.start, window.start), day: day, step: step)
                while found.count < count, start.addingTimeInterval(duration) <= min(hours.end, window.end) {
                    let slot = DateInterval(start: start, duration: duration)
                    if let end = busy.filter({ Self.overlap($0, slot) }).map(\.end).max() {
                        start = aligned(end, day: day, step: step)
                    } else {
                        found.append(slot)
                        start = aligned(slot.end, day: day, step: step)
                    }
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return found
    }

    /// The first multiple of `step` minutes that is not before `date`.
    private func aligned(_ date: Date, day: Date, step: Int) -> Date {
        let length = TimeInterval(step * 60)
        return day.addingTimeInterval((date.timeIntervalSince(day) / length).rounded(.up) * length)
    }

    /// `DateInterval.intersects` counts spans that only touch.
    private static func overlap(_ a: DateInterval, _ b: DateInterval) -> Bool { a.start < b.end && b.start < a.end }
}
