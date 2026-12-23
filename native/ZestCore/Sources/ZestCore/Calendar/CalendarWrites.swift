import Foundation

// What the app can change in a calendar: the types the interface fills in, and the form writes reach a backend in.

/// A new event.
public struct EventDraft: Hashable, Sendable {
    public var title: String
    public var location: String?
    /// The description; may be HTML.
    public var notes: String?
    /// A timed event without a zone gets the current one.
    public var time: EventTime
    /// iCalendar lines, `RRULE:FREQ=WEEKLY;BYDAY=MO`. Empty: the event does not repeat.
    public var recurrence: [String]
    /// Only `email`, `name` and `isOptional` matter here.
    public var attendees: [EventAttendee]
    /// Ask the provider for a video call. The link appears once the server has answered.
    public var addsConference: Bool
    /// Show the owner as free.
    public var isTransparent: Bool

    public init(title: String = "", location: String? = nil, notes: String? = nil, time: EventTime, recurrence: [String] = [],
                attendees: [EventAttendee] = [], addsConference: Bool = false, isTransparent: Bool = false) {
        self.title = title; self.location = location; self.notes = notes; self.time = time
        self.recurrence = recurrence; self.attendees = attendees
        self.addsConference = addsConference; self.isTransparent = isTransparent
    }
}

/// A change to an event. nil leaves the field alone, so set only what the user changed.
public struct EventPatch: Hashable, Sendable, Codable {
    public enum Conference: String, Sendable, Codable { case add, remove }

    public var title: String?
    /// An empty string clears it.
    public var location: String?
    /// An empty string clears it.
    public var notes: String?
    /// The new time of the occurrence being edited, whatever the scope: the engine works out the rest of the series.
    public var time: EventTime?
    /// Replaces all recurrence lines; an empty array stops the repetition. Ignored when only one occurrence of a
    /// series is edited.
    public var recurrence: [String]?
    /// The complete new list, the owner's own entry included. Answers of guests who stay are kept.
    public var attendees: [EventAttendee]?
    public var conference: Conference?
    public var isTransparent: Bool?
    /// Brings a cancelled event back. Only undoing needs it.
    package var restores = false

    public init(title: String? = nil, location: String? = nil, notes: String? = nil, time: EventTime? = nil,
                recurrence: [String]? = nil, attendees: [EventAttendee]? = nil, conference: Conference? = nil,
                isTransparent: Bool? = nil) {
        self.title = title; self.location = location; self.notes = notes; self.time = time
        self.recurrence = recurrence; self.attendees = attendees; self.conference = conference
        self.isTransparent = isTransparent
    }
}

/// Which occurrences of a series an edit or a deletion covers. Means nothing for a single event.
public enum RecurrenceScope: Sendable, CaseIterable {
    case this
    /// This occurrence and every later one: the series ends before it and, for an edit, a new one starts here.
    case following
    case all
}

/// Whether the provider writes to the guests about a change.
public enum GuestNotification: String, Sendable, Codable {
    case all, none
}

/// One request to the server that changes a calendar.
public struct CalendarWrite: Hashable, Sendable, Codable {
    public enum Target: Hashable, Sendable, Codable {
        /// A single event, a whole series, or an exception by its own id.
        case event(RemoteEventID)
        /// One occurrence, named by the series and its start there. It need not be an exception yet.
        case occurrence(of: RemoteEventID, at: OccurrenceKey)
    }

    public enum Action: Hashable, Sendable, Codable {
        /// The id is chosen by the app: that makes a repeated insert harmless, and later writes can refer to the
        /// event before the server has seen it.
        case insert(RemoteEvent, addsConference: Bool)
        case patch(Target, EventPatch)
        /// Deleting an occurrence leaves a cancelled exception.
        case delete(Target)
    }

    public var action: Action
    public var notify: GuestNotification
    /// The same for every attempt at this write.
    public var requestID: String

    public init(action: Action, notify: GuestNotification = .none, requestID: String = UUID().uuidString) {
        self.action = action; self.notify = notify; self.requestID = requestID
    }
}

/// Why an edit was not accepted. Nothing has changed when it is thrown.
public enum CalendarEditError: Error, Sendable, Equatable {
    case readOnlyCalendar
    /// The event, the occurrence or the calendar is no longer there.
    case eventNotFound
    /// The event ends before it starts.
    case invalidTime
    case invalidGuest(String)
    /// A series like "the second Tuesday of the month" cannot be moved to another day as a whole: its rule has to
    /// be changed. Its time of day can.
    case seriesDayIsFixed
}

extension CalendarEditError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .readOnlyCalendar: "This calendar is read-only."
        case .eventNotFound: "This event no longer exists."
        case .invalidTime: "The event can’t end before it starts."
        case let .invalidGuest(address): "“\(address)” isn’t a valid email address."
        case .seriesDayIsFixed: "To move this series to another day, change how it repeats."
        }
    }
}
