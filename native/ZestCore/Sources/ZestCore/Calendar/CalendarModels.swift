import Foundation

// Normalized calendar types, the same way Models.swift has them for mail. Identifiers are opaque above the backend.

public struct RemoteCalendarID: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct RemoteEventID: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

/// A date without a time. All-day events are stored this way: they have no time zone and start at midnight
/// wherever the user is.
public struct CalendarDay: Hashable, Sendable, Codable, Comparable {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) { self.year = year; self.month = month; self.day = day }

    /// `2026-12-23`, or the iCalendar form `20261223`.
    public init?(iso text: String) {
        let digits = text.filter { $0 != "-" }
        guard digits.count == 8, digits.allSatisfy(\.isASCII), let value = Int(digits) else { return nil }
        self.init(year: value / 10000, month: value / 100 % 100, day: value % 100)
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
    }

    public var iso: String {
        let pad = { (value: Int, width: Int) in String(repeating: "0", count: max(0, width - String(value).count)) + String(value) }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))"
    }

    /// The day that contains `date` in `timeZone`.
    public init(_ date: Date, in timeZone: TimeZone) {
        let parts = Self.calendar(timeZone).dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// Midnight at the start of the day in `timeZone`.
    public func start(in timeZone: TimeZone) -> Date {
        Self.calendar(timeZone).date(from: DateComponents(year: year, month: month, day: day)) ?? .distantPast
    }

    public func adding(days: Int) -> CalendarDay {
        let zone = TimeZone.gmt
        let moved = Self.calendar(zone).date(byAdding: .day, value: days, to: start(in: zone)) ?? start(in: zone)
        return CalendarDay(moved, in: zone)
    }

    public static func < (a: CalendarDay, b: CalendarDay) -> Bool {
        (a.year, a.month, a.day) < (b.year, b.month, b.day)
    }

    static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

/// When an event happens.
public enum EventTime: Hashable, Sendable, Codable {
    /// `end` is the day after the last one.
    case allDay(start: CalendarDay, end: CalendarDay)
    /// - Parameter timeZone: the IANA name the event was created in; recurrence is computed in it. nil means the
    ///   zone is unknown and the offset of `start` is all there is.
    case timed(start: Date, end: Date, timeZone: String?)

    public var isAllDay: Bool { if case .allDay = self { true } else { false } }

    /// Identifies this occurrence within its series.
    public var key: OccurrenceKey {
        switch self {
        case let .allDay(start, _): .day(start)
        case let .timed(start, _, _): .instant(start)
        }
    }

    /// The span on the time line as someone in `zone` sees it: an all-day event runs from their midnight.
    public func interval(in zone: TimeZone) -> DateInterval {
        switch self {
        case let .allDay(start, end):
            let from = start.start(in: zone)
            return DateInterval(start: from, end: max(from, end.start(in: zone)))
        case let .timed(start, end, _):
            return DateInterval(start: start, end: max(start, end))
        }
    }
}

/// The start of one occurrence of a recurring event as the series itself names it. An exception refers to the
/// occurrence it replaces by this value.
public enum OccurrenceKey: Hashable, Sendable, Codable {
    case day(CalendarDay)
    case instant(Date)
}

public enum EventStatus: String, Sendable, Codable {
    case confirmed, tentative, cancelled
}

public enum AttendeeResponse: String, Sendable, Codable, CaseIterable {
    case needsAction, accepted, tentative, declined
}

public struct EventAttendee: Hashable, Sendable, Codable {
    public var email: String
    public var name: String?
    public var response: AttendeeResponse
    /// The owner of the calendar the event was read from.
    public var isSelf: Bool
    public var isOrganizer: Bool
    public var isOptional: Bool
    /// A room or equipment, not a person.
    public var isResource: Bool
    /// What the guest wrote along with the answer.
    public var comment: String?

    public init(email: String, name: String? = nil, response: AttendeeResponse = .needsAction, isSelf: Bool = false,
                isOrganizer: Bool = false, isOptional: Bool = false, isResource: Bool = false, comment: String? = nil) {
        self.email = email; self.name = name; self.response = response; self.isSelf = isSelf
        self.isOrganizer = isOrganizer; self.isOptional = isOptional; self.isResource = isResource
        self.comment = comment
    }

    public var displayName: String { (name?.isEmpty == false ? name : nil) ?? email }
}

public struct RemoteCalendar: Hashable, Sendable, Identifiable {
    public var id: RemoteCalendarID
    public var name: String
    /// `#rrggbb` as the server shows this calendar, nil if it has no color.
    public var colorHex: String?
    /// The account's own calendar.
    public var isPrimary: Bool
    /// Events can be created and changed here.
    public var canEdit: Bool
    /// The server's own "shown in the list" flag: the starting value of the local one.
    public var isSelected: Bool
    public var timeZone: String?
    /// When to remind of events that leave it to the calendar: minutes before the start. Only notifications, no mail.
    public var defaultReminders: [Int]

    public init(id: RemoteCalendarID, name: String, colorHex: String? = nil, isPrimary: Bool = false,
                canEdit: Bool = false, isSelected: Bool = true, timeZone: String? = nil, defaultReminders: [Int] = []) {
        self.id = id; self.name = name; self.colorHex = colorHex; self.isPrimary = isPrimary
        self.canEdit = canEdit; self.isSelected = isSelected; self.timeZone = timeZone
        self.defaultReminders = defaultReminders
    }
}

/// An event as the server has it: a single event, the master of a series, or an exception of a series.
public struct RemoteEvent: Hashable, Sendable, Codable, Identifiable {
    public var id: RemoteEventID
    public var title: String
    public var location: String?
    /// The description; may be HTML.
    public var notes: String?
    public var time: EventTime
    /// iCalendar lines of a master: `RRULE:…`, `EXDATE…`, `RDATE…`. Empty for anything else.
    public var recurrence: [String]
    /// For an exception: the series it belongs to and the occurrence it replaces.
    public var masterID: RemoteEventID?
    public var originalStart: OccurrenceKey?
    /// A cancelled exception removes one occurrence of the series. A cancelled event of any other kind never
    /// gets here: the backend reports it as a removal.
    public var status: EventStatus
    public var organizer: EmailAddress?
    public var attendees: [EventAttendee]
    /// The link of the video call, if the event has one.
    public var conferenceURL: String?
    /// The event's page on the provider's site.
    public var webURL: String?
    /// The event does not make the owner busy.
    public var isTransparent: Bool
    public var updatedAt: Date?
    /// What the provider keeps about the event and the app does not show: visibility, color and so on, in a
    /// form only the backend reads. A copy of the event has to carry it. nil: not known yet, so the event must not be
    /// copied, or a private one could become visible.
    public var providerData: String?
    /// The UID of iCalendar: the same in every calendar and in the invitations sent by mail. A series and its exceptions
    /// share it. nil: not known yet.
    public var iCalUID: String?
    /// The version of the event as iCalendar counts it: the organizer raises it with every important change.
    public var sequence: Int?
    /// The owner's own reminders; other guests do not see them. nil: not known, so nothing reminds of the event.
    public var reminders: EventReminders?

    public init(id: RemoteEventID, title: String = "", location: String? = nil, notes: String? = nil, time: EventTime,
                recurrence: [String] = [], masterID: RemoteEventID? = nil, originalStart: OccurrenceKey? = nil,
                status: EventStatus = .confirmed, organizer: EmailAddress? = nil, attendees: [EventAttendee] = [],
                conferenceURL: String? = nil, webURL: String? = nil, isTransparent: Bool = false, updatedAt: Date? = nil,
                providerData: String? = nil, iCalUID: String? = nil, sequence: Int? = nil,
                reminders: EventReminders? = nil) {
        self.id = id; self.title = title; self.location = location; self.notes = notes; self.time = time
        self.recurrence = recurrence; self.masterID = masterID; self.originalStart = originalStart
        self.status = status; self.organizer = organizer; self.attendees = attendees
        self.conferenceURL = conferenceURL; self.webURL = webURL; self.isTransparent = isTransparent
        self.updatedAt = updatedAt; self.providerData = providerData
        self.iCalUID = iCalUID; self.sequence = sequence; self.reminders = reminders
    }

    /// How the owner of the calendar answered. nil: they are not among the guests (their own event, or no guests).
    public var myResponse: AttendeeResponse? { attendees.first(where: \.isSelf)?.response }
}

public struct CalendarChanges: Sendable {
    /// New and changed events, each one complete.
    public var upserts: [RemoteEvent]
    public var removals: [RemoteEventID]
    public var nextCursor: SyncCursor
    /// The cursor is stale. The other fields are not used; the engine reads the calendar again without a cursor
    /// and replaces what it had.
    public var resetRequired: Bool

    public init(upserts: [RemoteEvent] = [], removals: [RemoteEventID] = [], nextCursor: SyncCursor,
                resetRequired: Bool = false) {
        self.upserts = upserts; self.removals = removals; self.nextCursor = nextCursor
        self.resetRequired = resetRequired
    }
}

/// The boundary between the app and a calendar provider.
public protocol CalendarBackend: Sendable {
    /// Every calendar in the account's list, hidden ones excluded.
    func listCalendars() async throws -> [RemoteCalendar]

    /// Events of one calendar.
    ///
    /// - `cursor == nil`: everything that ends after `start`, masters of series included whenever they began, and
    ///   a cursor for what happens later.
    /// - Otherwise: what changed since the cursor, without regard to `start`.
    /// - The backend reads all pages itself: a calendar is small next to a mailbox.
    func changes(in calendar: RemoteCalendarID, since cursor: SyncCursor?, from start: Date) async throws -> CalendarChanges

    /// The event with this iCalendar UID as it is now: a single event, or a series with its exceptions. Empty: the
    /// calendar does not have it.
    func events(withUID uid: String, in calendar: RemoteCalendarID) async throws -> [RemoteEvent]

    /// When these people are busy within `window`, by the addresses as given. An address the provider says nothing about
    /// is `.unknown`, so every one of them is in the result.
    func busyTimes(of addresses: [String], in window: DateInterval) async throws -> [String: GuestAvailability]

    /// Performs one write and returns the event as the server has it afterwards; nil after a deletion.
    ///
    /// Has to be safe to repeat: after a lost response the engine sends the same write again. Deleting what is
    /// already gone is a success; inserting an id that exists returns the existing event; an event that has already
    /// moved is returned from its new calendar.
    ///
    /// - Throws: `CalendarError.unreachable` rather than `BackendError.offline` if the request certainly never left.
    func apply(_ write: CalendarWrite, in calendar: RemoteCalendarID) async throws -> RemoteEvent?
}

/// Refusals that only a calendar has. Everything else comes as `BackendError`.
public enum CalendarError: Error, Sendable, Equatable {
    /// The user signed in before the app asked for calendar access, or unticked it. Signing in again fixes it.
    case accessNotGranted
    /// The calendar service is switched off for the app's project or for the user's organization.
    case serviceUnavailable(String)
    /// No network, and the request was not sent.
    case unreachable
}
