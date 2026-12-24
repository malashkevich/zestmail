import SwiftUI
import ZestCore
import ZestStore

/// The calendar's part of the settings. Every change is saved and takes effect at once: see `CalendarModel.preferences`.
struct CalendarSettingsView: View {
    @Bindable var calendar: CalendarModel

    private static let durations = [15, 30, 45, 60, 90, 120]

    var body: some View {
        Form {
            Section {
                Picker("Week starts on", selection: $calendar.preferences.firstWeekday) {
                    Text("System default (\(systemWeekday))").tag(CalendarPreferences.FirstWeekday.system)
                    Divider()
                    Text("Monday").tag(CalendarPreferences.FirstWeekday.monday)
                    Text("Sunday").tag(CalendarPreferences.FirstWeekday.sunday)
                    Text("Saturday").tag(CalendarPreferences.FirstWeekday.saturday)
                }
                LabeledContent {
                    HStack(spacing: Theme.Space.s) {
                        hourPicker("Start of working hours", hours.start, 0...23) { WorkingHours(start: $0, end: hours.end) }
                        Text("to").foregroundStyle(Theme.Palette.textSecondary)
                        hourPicker("End of working hours", hours.end, (hours.start + 1)...24) { WorkingHours(start: hours.start, end: $0) }
                    }
                } label: {
                    Text("Working hours")
                    Text("The day and week views open here and dim the rest of the day.")
                }
            }
            Section {
                Picker("Default calendar", selection: $calendar.preferences.defaultCalendar) {
                    Text("Automatic").tag(CalendarReference?.none)
                    if let missing { Text("Unavailable (\(missing.accountEmail))").tag(CalendarReference?.some(missing)) }
                    ForEach(calendar.editor.editableGroups, id: \.account) { group in
                        Section(group.email) {
                            ForEach(group.calendars) { CalendarLabel(item: $0).tag(CalendarReference?.some($0.reference)) }
                        }
                    }
                }
                Picker("Default duration", selection: $calendar.preferences.eventDuration) {
                    ForEach(Set(Self.durations + [calendar.preferences.eventDuration]).sorted(), id: \.self) { Text(Self.duration($0)).tag($0) }
                }
            } header: {
                Text("New Events")
            }
            Section {
                Toggle(isOn: $calendar.preferences.remindersEnabled) {
                    Text("Event reminders")
                    Text("Each calendar has its own default time, and an event can have another.")
                }
                .tint(Theme.Palette.accent)
            }
        }
        .settingsForm()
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

    private func hourPicker(_ title: String, _ hour: Int, _ range: ClosedRange<Int>, _ change: @escaping (Int) -> WorkingHours) -> some View {
        Picker(title, selection: Binding { hour } set: { calendar.preferences.workingHours = change($0) }) {
            ForEach(range, id: \.self) { Text(Self.hour($0)).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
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
