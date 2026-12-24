import Foundation

/// When to remind the owner of an event. Only notifications: reminders by mail are the provider's business.
public enum EventReminders: Hashable, Sendable, Codable {
    /// As the calendar says: `RemoteCalendar.defaultReminders`.
    case calendarDefault
    /// Minutes before the start; empty means no reminders. For an all-day event the start is the owner's midnight.
    case custom([Int])

    /// Explicitly no reminders.
    public static let off = EventReminders.custom([])

    /// How many an event can have.
    public static let limit = 5
    /// How early a reminder can come: four weeks, in minutes.
    public static let maxMinutes = 40_320

    /// The minutes that apply to an event in a calendar with these defaults. The defaults are not for all-day events:
    /// "10 minutes before" would come in the middle of the night.
    public func minutes(default defaults: [Int], isAllDay: Bool) -> [Int] {
        switch self {
        case .calendarDefault: isAllDay ? [] : defaults
        case let .custom(minutes): minutes
        }
    }

    /// Without repetitions and impossible values, the last one before the event first, no more than `limit`.
    package var normalized: EventReminders {
        if case let .custom(minutes) = self { .custom(Array(Self.normalized(minutes).prefix(Self.limit))) } else { self }
    }

    package static func normalized(_ minutes: [Int]) -> [Int] {
        Set(minutes).filter { (0...maxMinutes).contains($0) }.sorted()
    }
}
