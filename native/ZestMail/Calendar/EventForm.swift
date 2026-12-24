import Foundation
import Observation
import ZestCore
import ZestStore

/// How an event repeats, as far as the editor can say it. Anything else is `.custom` and stays as it is.
enum EventRepeat: String, CaseIterable, Identifiable {
    case never, daily, weekdays, weekly, monthly, yearly, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .never: "Never"
        case .daily: "Every Day"
        case .weekdays: "Every Weekday"
        case .weekly: "Every Week"
        case .monthly: "Every Month"
        case .yearly: "Every Year"
        case .custom: "Custom"
        }
    }

    /// Without the day: an iCalendar rule takes it from the start of the event.
    var lines: [String] {
        switch self {
        case .never, .custom: []
        case .daily: ["RRULE:FREQ=DAILY"]
        case .weekdays: ["RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"]
        case .weekly: ["RRULE:FREQ=WEEKLY"]
        case .monthly: ["RRULE:FREQ=MONTHLY"]
        case .yearly: ["RRULE:FREQ=YEARLY"]
        }
    }

    /// - Parameter day: the day of the event the rule belongs to. "Weekly on Thursday" is just weekly for an event
    ///   on a Thursday.
    init(_ lines: [String], on day: CalendarDay) {
        let rules = lines.filter { $0.uppercased().hasPrefix("RRULE") }
        // Excluded dates do not change how the event repeats, added ones do.
        let hasDates = lines.contains { $0.uppercased().hasPrefix("RDATE") }
        guard !lines.isEmpty else { self = .never; return }
        guard rules.count == 1, !hasDates, let rule = RecurrenceRule(parsing: rules[0]), rule.interval == 1, rule.count == nil,
              rule.until == nil, rule.bySetPosition.isEmpty, rule.byDay.allSatisfy({ $0.ordinal == nil }) else { self = .custom; return }
        let weekdays = Set(rule.byDay.map(\.weekday))
        let isOnDay = rule.byMonthDay.isEmpty || rule.byMonthDay == [day.day]
        switch rule.frequency {
        case .daily where weekdays.isEmpty && rule.byMonthDay.isEmpty && rule.byMonth.isEmpty: self = .daily
        case .weekly where rule.byMonthDay.isEmpty && rule.byMonth.isEmpty && weekdays == [2, 3, 4, 5, 6]: self = .weekdays
        case .weekly where rule.byMonthDay.isEmpty && rule.byMonth.isEmpty && (weekdays.isEmpty || weekdays == [day.weekday]): self = .weekly
        case .monthly where weekdays.isEmpty && rule.byMonth.isEmpty && isOnDay: self = .monthly
        case .yearly where weekdays.isEmpty && isOnDay && (rule.byMonth.isEmpty || rule.byMonth == [day.month]): self = .yearly
        default: self = .custom
        }
    }
}

extension CalendarDay {
    /// 1 is Sunday … 7 is Saturday.
    var weekday: Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.component(.weekday, from: start(in: .gmt))
    }
}

extension EventTime {
    /// The day the event starts on in its own zone.
    var firstDay: CalendarDay {
        switch self {
        case let .allDay(start, _): start
        case let .timed(start, _, zone): CalendarDay(start, in: zone.flatMap(TimeZone.init(identifier:)) ?? .current)
        }
    }
}

/// What is typed in the event editor: a new event, or the changes to an existing one.
@Observable @MainActor
final class EventForm: Identifiable {
    /// nil: the event is new.
    let occurrence: EventOccurrence?
    var title = ""
    var isAllDay: Bool
    /// The hours are kept while the event is all-day, so that switching back returns them.
    var start: Date {
        // Moving the start moves the whole event: the length is what people mean to keep.
        didSet { end = end.addingTimeInterval(start.timeIntervalSince(oldValue)) }
    }
    /// For an all-day event, any moment of its last day.
    var end: Date
    var repeats: EventRepeat = .never
    var calendar: CalendarID
    var location = ""
    /// Without the owner and rooms: those are kept aside.
    var guests: [EmailAddress] = []
    var hasConference = false
    var notes = ""
    var isFree = false
    var reminders = EventReminders.calendarDefault

    /// Why the event cannot be saved.
    var problem: String?
    var isSaving = false

    /// The event had a video call when the editor opened.
    let hadConference: Bool
    let originalRepeats: EventRepeat
    let originalReminders: EventReminders

    @ObservationIgnored private let zone: TimeZone
    @ObservationIgnored private let original: EventDetails?
    @ObservationIgnored private let originalTime: EventTime?
    @ObservationIgnored private let originalNotes: String
    /// A rule of a new event that the picker has no words for.
    @ObservationIgnored private let customRule: [String]

    var isNew: Bool { occurrence == nil }
    /// The event goes to another calendar.
    var changesCalendar: Bool { occurrence.map { $0.calendar != calendar } ?? false }
    /// The event repeats, and its series is in the calendar.
    var isSeries: Bool { original?.series != nil }
    /// An invitation to one occurrence of someone's series: there is no series here to repeat in another way.
    var isLoneOccurrence: Bool { occurrence?.isRecurring == true && !isSeries }
    /// A new rule makes a new series, and it starts from the day this event had in the old one, not from the day it was
    /// moved to. nil: they are the same, or the rule has not changed.
    var newSeriesDay: Date? {
        guard changesRepeat, repeats != .never, isSeries, let key = original?.originalStart, let originalTime else { return nil }
        let before = switch key {
        case let .day(day): day
        case let .instant(date): CalendarDay(date, in: zone)
        }
        let now = switch originalTime {
        case let .allDay(start, _): start
        case let .timed(start, _, _): CalendarDay(start, in: zone)
        }
        return before == now ? nil : before.start(in: zone)
    }
    var hadGuests: Bool { original.map { !Self.guests(of: $0).isEmpty } ?? false }

    /// When the event was before it was changed; nil for a new one.
    var originalSpan: DateInterval? { originalTime?.interval(in: zone) }
    /// Addresses, in lowercase, of the guests who have the event in their calendars.
    var attending: Set<String> { addresses((original?.attendees ?? []).filter { $0.response != .declined }.map(\.email)) }

    /// A new event.
    /// - Parameter end: the moment it ends; for an all-day event, the start of the day after the last one.
    convenience init(start: Date, end: Date, isAllDay: Bool, in calendar: CalendarID, system: Calendar, preferences: CalendarPreferences) {
        let zone = system.timeZone
        self.init(EventDraft(time: isAllDay ? .allDay(start: CalendarDay(start, in: zone), end: CalendarDay(end, in: zone))
                                : .timed(start: start, end: end, timeZone: zone.identifier)),
                  in: calendar, system: system, preferences: preferences)
    }

    /// A new event that something is already known about.
    init(_ draft: EventDraft, in calendar: CalendarID, system: Calendar, preferences: CalendarPreferences) {
        let span = draft.time.interval(in: system.timeZone), rule = EventRepeat(draft.recurrence, on: draft.time.firstDay)
        occurrence = nil; original = nil; originalTime = nil; originalNotes = ""
        hadConference = false; originalRepeats = rule; originalReminders = draft.reminders
        customRule = rule == .custom ? draft.recurrence : []
        zone = system.timeZone
        self.calendar = calendar
        isAllDay = draft.time.isAllDay
        (start, end) = draft.time.isAllDay ? Self.withHours(span.start, span.end, system, preferences) : (span.start, span.end)
        title = draft.title
        location = draft.location ?? ""
        notes = draft.notes ?? ""
        repeats = rule
        guests = draft.attendees.map { EmailAddress(name: $0.name, email: $0.email) }
        hasConference = draft.addsConference
        isFree = draft.isTransparent
        reminders = draft.reminders
    }

    /// An existing event, with the time of the occurrence that was opened.
    init(_ occurrence: EventOccurrence, details: EventDetails, system: Calendar, preferences: CalendarPreferences) {
        self.occurrence = occurrence
        original = details
        zone = system.timeZone
        calendar = occurrence.calendar
        isAllDay = occurrence.isAllDay
        (start, end) = occurrence.isAllDay ? Self.withHours(occurrence.start, occurrence.end, system, preferences) : (occurrence.start, occurrence.end)
        originalTime = occurrence.time
        originalNotes = details.notes.map(EventCard.plainText) ?? ""
        // An occurrence moved on its own may be on a day the rule does not name.
        originalRepeats = EventRepeat(details.recurrence, on: details.isException ? details.series?.time.firstDay ?? occurrence.time.firstDay : occurrence.time.firstDay)
        customRule = []
        // Not known yet looks like the default, and stays as it is unless the user chooses something.
        originalReminders = details.reminders ?? .calendarDefault
        hadConference = details.conferenceURL != nil
        title = details.title
        location = details.location ?? ""
        notes = originalNotes
        repeats = originalRepeats
        guests = Self.guests(of: details).map { EmailAddress(name: $0.name, email: $0.email) }
        hasConference = hadConference
        isFree = details.isTransparent
        reminders = originalReminders
    }

    /// The beginning of the working hours on the first day, the usual length later on the last one: what an all-day event
    /// gets when it stops being one.
    private static func withHours(_ start: Date, _ end: Date, _ system: Calendar, _ preferences: CalendarPreferences) -> (Date, Date) {
        let last = max(start, end.addingTimeInterval(-1)), hours = preferences.workingHours
        let until = (hours.interval(on: last, in: system)?.start ?? last).addingTimeInterval(TimeInterval(preferences.eventDuration * 60))
        // Still on that day: while the event is all-day, the end only names its last day.
        let midnight = system.date(byAdding: .day, value: 1, to: system.startOfDay(for: last)) ?? until
        return (hours.interval(on: start, in: system)?.start ?? start, min(until, midnight.addingTimeInterval(-60)))
    }

    /// People other than the owner; rooms are not people.
    static func guests(of details: EventDetails) -> [EventAttendee] { details.attendees.filter { !$0.isSelf && !$0.isResource } }

    // MARK: - What to save

    var time: EventTime {
        if isAllDay {
            // An evening that ends at midnight does not take the next day.
            let last = end > start && CalendarDay(end, in: zone).start(in: zone) == end ? end.addingTimeInterval(-1) : end
            return .allDay(start: CalendarDay(start, in: zone), end: CalendarDay(last, in: zone).adding(days: 1))
        }
        // An event made in another zone stays in it: a series is computed there.
        if case let .timed(_, _, name) = originalTime { return .timed(start: start, end: end, timeZone: name) }
        return .timed(start: start, end: end, timeZone: zone.identifier)
    }

    var draft: EventDraft {
        EventDraft(title: title.trimmingCharacters(in: .whitespacesAndNewlines), location: location, notes: notes, time: time,
                   recurrence: repeats == .custom ? customRule : repeats.lines,
                   attendees: guests.map { EventAttendee(email: $0.email, name: $0.name) }, addsConference: hasConference, isTransparent: isFree,
                   reminders: reminders)
    }

    /// Only what was changed: the rest of the event may have changed elsewhere meanwhile.
    var patch: EventPatch {
        guard let original else { return EventPatch() }
        var patch = EventPatch()
        if title != original.title { patch.title = title.trimmingCharacters(in: .whitespacesAndNewlines) }
        if location != original.location ?? "" { patch.location = location }
        // The original may be HTML, so it is replaced only by an edited text.
        if notes != originalNotes { patch.notes = notes }
        if time != originalTime { patch.time = time }
        if changesRepeat { patch.recurrence = repeats.lines }
        if addresses(guests.map(\.email)) != addresses(Self.guests(of: original).map(\.email)) {
            let known = Self.guests(of: original)
            patch.attendees = original.attendees.filter { $0.isSelf || $0.isResource } + guests.map { guest in
                known.first { $0.email.lowercased() == guest.email.lowercased() } ?? EventAttendee(email: guest.email, name: guest.name)
            }
        }
        if hasConference != hadConference { patch.conference = hasConference ? .add : .remove }
        if isFree != original.isTransparent { patch.isTransparent = isFree }
        if reminders != originalReminders { patch.reminders = reminders }
        return patch
    }

    var changesRepeat: Bool { repeats != originalRepeats && repeats != .custom }

    private func addresses(_ list: [String]) -> Set<String> { Set(list.map { $0.lowercased() }) }

    /// Anyone who would get a letter about this edit, those just removed included.
    func hasGuests(owner: String) -> Bool {
        !addresses(guests.map(\.email) + (original.map(Self.guests)?.map(\.email) ?? [])).subtracting([owner.lowercased()]).isEmpty
    }

    /// Checked before any question is asked; the engine checks the same.
    func validate() throws {
        switch time {
        case let .allDay(start, end): if end <= start { throw CalendarEditError.invalidTime }
        case let .timed(start, end, _): if end < start { throw CalendarEditError.invalidTime }
        }
        if let wrong = guests.first(where: { !$0.isValid }) { throw CalendarEditError.invalidGuest(wrong.email) }
    }

    /// Which parts of the series this edit can be about.
    var scopes: [RecurrenceScope] {
        guard let occurrence, isSeries || !occurrence.isRecurring else { return [.this] }
        guard changesRepeat, let series = original?.series else { return RecurrenceScope.allCases }
        // One occurrence cannot repeat in its own way. The whole series can take the new rule only if it starts on a
        // day the rule names; otherwise the occurrences would jump to the day of the first one.
        let first = series.time.firstDay, opened = occurrence.time.firstDay
        let isAligned = switch repeats {
        case .daily, .weekdays: true
        case .weekly: first.weekday == opened.weekday
        case .monthly: first.day == opened.day
        case .yearly: first.day == opened.day && first.month == opened.month
        // A series that stops repeating keeps one event, and it should be the one on the screen.
        case .never, .custom: false
        }
        return isAligned ? [.following, .all] : [.following]
    }
}
