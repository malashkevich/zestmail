import Foundation

/// Names a calendar for longer than a database lives: its ids start over when the mailbox is added again.
public struct CalendarReference: Hashable, Sendable, Codable {
    /// In lowercase.
    public let accountEmail: String
    public let calendar: RemoteCalendarID

    public init(accountEmail: String, calendar: RemoteCalendarID) {
        self.accountEmail = accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.calendar = calendar
    }
}

/// The user's calendar settings, the same for all accounts. A value: read it with `init(from:)`, change it, `save(to:)`.
public struct CalendarPreferences: Hashable, Sendable, Codable {
    public enum FirstWeekday: String, Sendable, Codable, CaseIterable {
        /// As in System Settings.
        case system
        case monday, sunday, saturday

        /// The calendar with its weeks starting on this day.
        /// - Parameter calendar: the system's own (`Calendar.current`): `.system` leaves it as it is.
        public func applied(to calendar: Calendar) -> Calendar {
            var calendar = calendar
            switch self {
            case .system: break
            case .sunday: calendar.firstWeekday = 1
            case .monday: calendar.firstWeekday = 2
            case .saturday: calendar.firstWeekday = 7
            }
            return calendar
        }
    }

    public static let defaultEventDuration = 60

    public var firstWeekday: FirstWeekday
    /// Where new events go. nil: the app chooses. The calendar may be gone; `[CalendarInfo].forNewEvents` handles that.
    public var defaultCalendar: CalendarReference?
    /// The length of a new event, in minutes.
    public var eventDuration: Int
    public var workingHours: WorkingHours
    /// Notifications about events, in all calendars.
    public var remindersEnabled: Bool

    public init(firstWeekday: FirstWeekday = .system, defaultCalendar: CalendarReference? = nil,
                eventDuration: Int = CalendarPreferences.defaultEventDuration, workingHours: WorkingHours = WorkingHours(),
                remindersEnabled: Bool = true) {
        self.firstWeekday = firstWeekday; self.defaultCalendar = defaultCalendar; self.eventDuration = eventDuration
        self.workingHours = workingHours; self.remindersEnabled = remindersEnabled
    }

    /// A setting that is missing or unreadable (another version of the app wrote it) gets its default, the others stay.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ type: T.Type = T.self) -> T? { (try? values.decodeIfPresent(type, forKey: key)) ?? nil }
        let hours = read(.workingHours, WorkingHours.self) ?? WorkingHours()
        let duration = read(.eventDuration, Int.self) ?? Self.defaultEventDuration
        self.init(firstWeekday: read(.firstWeekday) ?? .system, defaultCalendar: read(.defaultCalendar),
                  eventDuration: duration > 0 ? duration : Self.defaultEventDuration,
                  workingHours: WorkingHours(start: hours.start, end: hours.end), remindersEnabled: read(.remindersEnabled) ?? true)
    }

    // MARK: - Storage

    static let key = "calendar.preferences"

    /// What was saved, or the defaults.
    public init(from defaults: UserDefaults) {
        self = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
