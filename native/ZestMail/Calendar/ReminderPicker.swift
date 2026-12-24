import SwiftUI
import ZestCore

/// When to remind of an event: the choices of the editor and of the card. Goes inside a `Picker` or a menu.
struct ReminderPicker: View {
    @Binding var selection: EventReminders
    /// What "as the calendar says" means here.
    let defaults: [Int]
    let isAllDay: Bool
    /// The event's own reminders when it was opened: they stay on the list whatever is chosen instead.
    var original = EventReminders.calendarDefault

    /// Minutes before the start.
    private static let presets = [0, 5, 10, 15, 30, 60, 1440]
    /// The start of an all-day event is midnight, so these come at nine in the morning a day, two days and a week before.
    private static let allDayPresets = [900, 2340, 9540]

    var body: some View {
        let presets = (isAllDay ? Self.allDayPresets : Self.presets).map { EventReminders.custom([$0]) }
        Picker("Reminder", selection: $selection) {
            Text("Calendar default (\(ReminderText.list(EventReminders.calendarDefault.minutes(default: defaults, isAllDay: isAllDay), isAllDay: isAllDay) ?? "none"))")
                .tag(EventReminders.calendarDefault)
            Text("None").tag(EventReminders.off)
            Divider()
            // Several reminders, or a time that is not among the presets.
            ForEach(Self.others([original, selection], besides: presets), id: \.self) { item in
                if case let .custom(minutes) = item { Text(ReminderText.list(minutes, isAllDay: isAllDay) ?? "None").tag(item) }
            }
            ForEach(presets, id: \.self) { item in
                if case let .custom(minutes) = item { Text(ReminderText.list(minutes, isAllDay: isAllDay) ?? "None").tag(item) }
            }
        }
    }

    private static func others(_ items: [EventReminders], besides presets: [EventReminders]) -> [EventReminders] {
        var found: [EventReminders] = []
        for item in items where item != .calendarDefault && item != .off && !presets.contains(item) && !found.contains(item) { found.append(item) }
        return found
    }
}

/// Reminders in words.
enum ReminderText {
    /// "10 minutes before, 1 day before"; nil when there are none.
    static func list(_ minutes: [Int], isAllDay: Bool) -> String? {
        minutes.isEmpty ? nil : minutes.sorted().map { isAllDay ? allDay($0) : timed($0) }.joined(separator: ", ")
    }

    private static func timed(_ minutes: Int) -> String {
        if minutes == 0 { return "At time of event" }
        for (length, name) in [(10_080, "week"), (1440, "day"), (60, "hour")] where minutes % length == 0 {
            return "\(count(minutes / length, name)) before"
        }
        return "\(count(minutes, "minute")) before"
    }

    /// Counted back from midnight, but nobody thinks of an all-day event that way: "1 day before at 9:00".
    private static func allDay(_ minutes: Int) -> String {
        let days = (minutes + 1439) / 1440, minute = days * 1440 - minutes
        let time = Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
        let day = days == 0 ? "On the day" : days % 7 == 0 ? "\(count(days / 7, "week")) before" : "\(count(days, "day")) before"
        return "\(day) at \(time.formatted(.dateTime.hour().minute()))"
    }

    private static func count(_ number: Int, _ name: String) -> String { "\(number) \(name)\(number == 1 ? "" : "s")" }
}
