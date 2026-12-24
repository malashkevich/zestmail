import SwiftUI
import ZestCore
import ZestStore

/// The calendar's part of the settings. Every change is saved and takes effect at once: see `CalendarModel.preferences`.
struct CalendarSettingsView: View {
    @Bindable var calendar: CalendarModel

    private static let durations = [15, 30, 45, 60, 90, 120]

    var body: some View {
        SettingsPage(.calendar) {
            SettingsSection("Week") {
                SettingsRow(title: "Week starts on") {
                    SettingsMenu("Week starts on", selection: $calendar.preferences.firstWeekday, choices: [.system, .monday, .sunday, .saturday]) {
                        switch $0 {
                        case .system: "System default (\(systemWeekday))"
                        case .monday: "Monday"
                        case .sunday: "Sunday"
                        case .saturday: "Saturday"
                        }
                    }
                }
                SettingsRow(title: "Working hours", detail: "The day and week views open here and dim the rest.") {
                    HStack(spacing: Theme.Space.s) {
                        hourMenu("Start of working hours", hours.start, 0...23) { WorkingHours(start: $0, end: hours.end) }
                        Text("to").font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary)
                        hourMenu("End of working hours", hours.end, (hours.start + 1)...24) { WorkingHours(start: hours.start, end: $0) }
                    }
                }
            }
            SettingsSection("New Events") {
                SettingsRow(title: "Default calendar") {
                    SettingsMenu(title: "Default calendar", value: defaultCalendar, selection: $calendar.preferences.defaultCalendar) {
                        Text("Automatic").tag(CalendarReference?.none)
                        if let missing { Text(Self.unavailable(missing)).tag(CalendarReference?.some(missing)) }
                        ForEach(calendar.editor.editableGroups, id: \.account) { group in
                            Section(group.email) {
                                ForEach(group.calendars) { CalendarLabel(item: $0).tag(CalendarReference?.some($0.reference)) }
                            }
                        }
                    }
                }
                SettingsRow(title: "Default duration") {
                    SettingsMenu("Default duration", selection: $calendar.preferences.eventDuration,
                                 choices: Set(Self.durations + [calendar.preferences.eventDuration]).sorted(), name: Self.duration)
                }
            }
            SettingsSection("Reminders") {
                SettingsToggle(title: "Event reminders", detail: "Each calendar has its own default time, and an event can have another.",
                               isOn: $calendar.preferences.remindersEnabled)
            }
        }
    }

    private var hours: WorkingHours { calendar.preferences.workingHours }

    private var systemWeekday: String {
        let system = Calendar.current
        return system.standaloneWeekdaySymbols[system.firstWeekday - 1]
    }

    /// The chosen calendar has gone with its account, or can no longer be changed. New events go as if none was chosen.
    private var missing: CalendarReference? {
        guard let chosen = calendar.preferences.defaultCalendar,
              !calendar.calendars.contains(where: { $0.canEdit && $0.reference == chosen }) else { return nil }
        return chosen
    }

    private var defaultCalendar: String {
        if let missing { return Self.unavailable(missing) }
        guard let chosen = calendar.preferences.defaultCalendar else { return "Automatic" }
        return calendar.calendars.first { $0.reference == chosen }.map(EventText.name) ?? ""
    }

    private static func unavailable(_ calendar: CalendarReference) -> String { "Unavailable (\(calendar.accountEmail))" }

    private func hourMenu(_ title: String, _ hour: Int, _ range: ClosedRange<Int>, _ change: @escaping (Int) -> WorkingHours) -> some View {
        SettingsMenu(title, selection: Binding { hour } set: { calendar.preferences.workingHours = change($0) }, choices: Array(range), name: Self.hour)
    }

    private static func hour(_ hour: Int) -> String {
        guard hour < 24, let date = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) else { return "Midnight" }
        return EventText.time(date)
    }

    private static func duration(_ minutes: Int) -> String {
        let hours = minutes / 60, rest = minutes % 60
        return [hours > 0 ? "\(hours) hour\(hours == 1 ? "" : "s")" : nil, rest > 0 ? "\(rest) minutes" : nil].compactMap(\.self).joined(separator: " ")
    }
}

/// A calendar in a menu: its colour and name.
struct CalendarLabel: View {
    let item: CalendarInfo

    var body: some View {
        Label { Text(EventText.name(item)) } icon: { Image(nsImage: Self.dot(CalendarModel.color(of: item))) }
            .labelStyle(.titleAndIcon)
    }

    /// A menu shows only images, and in their own colours only if they are not templates.
    private static func dot(_ color: Color) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { bounds in
            NSColor(color).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}
