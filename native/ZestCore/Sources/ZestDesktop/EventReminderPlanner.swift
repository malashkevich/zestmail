import Foundation
import ZestCore
import ZestStore

/// One reminder of one occurrence, for remembering that it has been shown. The start is a part of it: an event that is
/// moved reminds anew, one that is only edited does not.
public struct EventReminderKey: Hashable, Sendable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(_ occurrence: EventOccurrence, minutes: Int) {
        let start = switch occurrence.time.key {
        case let .day(day): day.iso
        case let .instant(date): String(Int64(date.timeIntervalSince1970))
        }
        rawValue = "\(occurrence.calendar.rawValue)/\(occurrence.seriesID.rawValue)/\(start)/\(minutes)"
    }
}

/// A reminder to show now.
public struct DueEventReminder: Hashable, Sendable {
    public var occurrence: EventOccurrence
    /// What it stands for: several reminders of one occurrence that are due at once are shown as one.
    public var keys: Set<EventReminderKey>
}

public struct EventReminderPlan: Hashable, Sendable {
    /// By the start of the event.
    public var due: [DueEventReminder]
    /// When the next one becomes due. nil: none among the given occurrences.
    public var next: Date?
}

/// Decides which reminders are due. The rule:
///
/// - A reminder becomes due so many minutes before the start as `EventOccurrence.reminders` says. For an all-day event the
///   start is the owner's midnight, and only reminders set on the event itself count (`EventReminders.minutes`).
/// - One that was missed (the app was closed, the Mac was asleep, the event has just appeared) is still shown until
///   `lateness` after the start, but never after the end.
/// - Cancelled events and those the owner declined do not remind.
public enum EventReminderPlanner {
    /// How long after the start a missed reminder is still of use: one can join late, but not much later.
    public static let lateness: TimeInterval = 5 * 60

    /// - Parameter shown: reminders that must not be shown again.
    public static func plan(for occurrences: [EventOccurrence], now: Date, shown: Set<EventReminderKey>) -> EventReminderPlan {
        var plan = EventReminderPlan(due: [], next: nil)
        for occurrence in occurrences where canRemind(of: occurrence) && now < deadline(of: occurrence) {
            var due: Set<EventReminderKey> = []
            for minutes in occurrence.reminders {
                let key = EventReminderKey(occurrence, minutes: minutes)
                guard !shown.contains(key) else { continue }
                let moment = occurrence.start.addingTimeInterval(TimeInterval(-minutes * 60))
                if moment <= now { due.insert(key) } else { plan.next = min(plan.next ?? moment, moment) }
            }
            if !due.isEmpty { plan.due.append(DueEventReminder(occurrence: occurrence, keys: due)) }
        }
        plan.due.sort { ($0.occurrence.start, $0.occurrence.id) < ($1.occurrence.start, $1.occurrence.id) }
        return plan
    }

    /// The occurrence is one to remind of at all, whatever the time.
    static func canRemind(of occurrence: EventOccurrence) -> Bool {
        occurrence.status != .cancelled && occurrence.myResponse != .declined
    }

    private static func deadline(of occurrence: EventOccurrence) -> Date {
        // An event without length would be over at the very moment it starts.
        min(occurrence.start.addingTimeInterval(lateness), max(occurrence.end, occurrence.start.addingTimeInterval(60)))
    }
}

extension MailNotification {
    /// The reminder as it is shown at `now`.
    /// - Parameter calendar: tells today from tomorrow; its locale and time zone write the time.
    public static func reminder(of occurrence: EventOccurrence, now: Date, calendar: Calendar = .current) -> MailNotification {
        let link = occurrence.conferenceURL.flatMap(URL.init(string:)).flatMap { ["https", "http"].contains($0.scheme?.lowercased()) ? $0 : nil }
        return MailNotification(target: .event(occurrence.account, occurrence.id), title: occurrence.title.isEmpty ? "(No title)" : occurrence.title,
                                subtitle: when(occurrence, now: now, calendar: calendar), body: occurrence.location ?? "",
                                group: "calendar-\(occurrence.account.rawValue)", url: link)
    }

    /// "In 10 minutes", "Now", "Today at 15:00", "Tomorrow", "Mon, Dec 28 at 15:00".
    private static func when(_ occurrence: EventOccurrence, now: Date, calendar: Calendar) -> String {
        let minutes = Int((occurrence.start.timeIntervalSince(now) / 60).rounded())
        if !occurrence.isAllDay {
            if minutes <= 0 { return "Now" }
            if minutes < 60 { return minutes == 1 ? "In 1 minute" : "In \(minutes) minutes" }
        }
        var style = Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: occurrence.start)).day ?? 0
        let day = switch days {
        case ...0: "Today"
        case 1: "Tomorrow"
        default: occurrence.start.formatted(style.weekday(.abbreviated).month(.abbreviated).day())
        }
        guard !occurrence.isAllDay else { return day }
        style = style.hour().minute()
        return "\(day) at \(occurrence.start.formatted(style))"
    }
}
