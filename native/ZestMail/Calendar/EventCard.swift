import AppKit
import SwiftUI
import ZestCore
import ZestStore

/// The card of one event: when, where, who, and the way in to the call.
struct EventCard: View {
    let calendar: CalendarModel
    let occurrence: EventOccurrence

    @State private var details: EventDetails?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            header
            if isInvitation { going }
            if let url = link(occurrence.conferenceURL) {
                Button { NSWorkspace.shared.open(url) } label: {
                    Label("Join Call", systemImage: "video.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(AccentButtonStyle())
                .help(url.host() ?? "Join")
            }
            if let location = occurrence.location {
                row("mappin.and.ellipse") { Text(location).textSelection(.enabled) }
            }
            reminder
            if let details {
                if !people(details).isEmpty { guests(details) }
                if let notes = details.notes.map(Self.plainText), !notes.isEmpty {
                    row("text.alignleft") {
                        Text(notes).lineLimit(8).textSelection(.enabled)
                    }
                }
                row("calendar") {
                    Text("\(EventText.name(details.calendar)) · \(details.calendar.accountEmail)")
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                if !isOrganizedHere, calendar.editor.canEdit(occurrence) {
                    row("lock") {
                        Text(CalendarEditor.notOrganizer).foregroundStyle(Theme.Palette.textTertiary)
                    }
                }
                if let url = link(details.webURL) {
                    Button("Open in Google Calendar") { NSWorkspace.shared.open(url) }
                        .buttonStyle(.plain)
                        .font(Theme.Font.smallMedium)
                        .foregroundStyle(Theme.Palette.accentText)
                }
            }
        }
        .font(Theme.Font.small)
        .foregroundStyle(Theme.Palette.textPrimary)
        .padding(Theme.Space.l)
        .frame(width: 360, alignment: .leading)
        .task(id: occurrence.event) {
            // The card follows the event while it is open: an answer of a guest arrives with the next check.
            do {
                for try await found in calendar.store.eventDetails(occurrence.event).values { details = found }
            } catch {}
        }
    }

    private var role: EventRole? { details.map(EventRole.init) ?? calendar.knownRole(of: occurrence) }
    private var isInvitation: Bool { role?.isInvited == true }
    private var isOrganizedHere: Bool { role?.isOrganizedHere != false }

    private var going: some View {
        HStack(spacing: Theme.Space.m) {
            Text("Going?")
                .font(Theme.Font.bodyMedium)
                .foregroundStyle(occurrence.myResponse == .needsAction ? Theme.Palette.flag : Theme.Palette.textPrimary)
            AnswerButtons(titles: AnswerButtons.words, current: occurrence.myResponse) { response in
                Task { await calendar.editor.respond(to: occurrence, response) }
            }
        }
    }

    /// The owner's reminders can be changed in someone else's event too, and there is no editor for that one.
    @ViewBuilder
    private var reminder: some View {
        let text = ReminderText.list(occurrence.reminders, isAllDay: occurrence.isAllDay)
        if let details, !isOrganizedHere, calendar.editor.canEdit(occurrence) {
            let current = details.reminders ?? .calendarDefault
            row("bell") {
                Menu {
                    ReminderPicker(selection: Binding { current } set: { new in
                        if new != current { Task { await calendar.editor.setReminders(of: occurrence, new) } }
                    }, defaults: details.calendar.defaultReminders, isAllDay: occurrence.isAllDay, original: current)
                        .pickerStyle(.inline)
                        .labelsHidden()
                } label: {
                    HStack(spacing: 4) {
                        Text(text ?? "No reminder")
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.Palette.textTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help("Change the reminder. Only you see it.")
                .accessibilityLabel("Reminder: \(text ?? "none")")
            }
        } else if let text {
            row("bell") { Text(text) }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            RoundedRectangle(cornerRadius: 3).fill(calendar.color(of: occurrence.calendar)).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 3) {
                Text(EventText.title(occurrence))
                    .font(Theme.Font.conversationTitle)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Text(when)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let repeats = details.flatMap({ Self.repeats($0.recurrence) }) {
                    Label(repeats, systemImage: "repeat")
                        .labelStyle(.titleAndIcon)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                if let answer, !isInvitation {
                    Text(answer.text)
                        .font(Theme.Font.caption)
                        .foregroundStyle(answer.isWaiting ? Theme.Palette.flag : Theme.Palette.textTertiary)
                }
            }
            if calendar.editor.canEdit(occurrence) {
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    if isOrganizedHere {
                        PlainIconButton(systemImage: "pencil", help: ActionHint.text("Edit", key: "⏎")) {
                            Task { await calendar.editor.edit(occurrence) }
                        }
                    }
                    PlainIconButton(systemImage: "trash", help: ActionHint.text("Delete", key: "⌫")) {
                        Task { await calendar.editor.delete(occurrence) }
                    }
                }
            }
        }
    }

    private var when: String { EventText.when(occurrence.time, calendar.calendar) }

    private var answer: (text: String, isWaiting: Bool)? {
        switch occurrence.myResponse {
        case .needsAction: ("Waiting for your answer", true)
        case .accepted: ("You’re going", false)
        case .tentative: ("You answered maybe", false)
        case .declined: ("You declined", false)
        case nil: nil
        }
    }

    // MARK: - Guests

    /// People, without rooms; the organizer first.
    private func people(_ details: EventDetails) -> [EventAttendee] {
        details.attendees.filter { !$0.isResource }.sorted { ($0.isOrganizer ? 0 : 1, $0.displayName.lowercased()) < ($1.isOrganizer ? 0 : 1, $1.displayName.lowercased()) }
    }

    private func guests(_ details: EventDetails) -> some View {
        let people = people(details)
        let going = people.filter { $0.response == .accepted }.count
        return row("person.2") {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(people.count) guest\(people.count == 1 ? "" : "s") · \(going) going")
                    .foregroundStyle(Theme.Palette.textSecondary)
                ForEach(people.prefix(8), id: \.email) { person in
                    HStack(spacing: 6) {
                        Image(systemName: Self.mark(person.response))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Self.tint(person.response))
                            .frame(width: 14)
                            .accessibilityLabel(Self.word(person.response))
                        Text(person.isSelf ? "You" : person.displayName).lineLimit(1)
                        if person.isOrganizer {
                            Text("organizer").font(Theme.Font.caption).foregroundStyle(Theme.Palette.textTertiary)
                        } else if person.isOptional {
                            Text("optional").font(Theme.Font.caption).foregroundStyle(Theme.Palette.textTertiary)
                        }
                    }
                    .help(person.email)
                }
                if people.count > 8 {
                    Text("and \(people.count - 8) more").foregroundStyle(Theme.Palette.textTertiary)
                }
            }
        }
    }

    static func mark(_ response: AttendeeResponse) -> String {
        switch response {
        case .accepted: "checkmark.circle.fill"
        case .declined: "xmark.circle.fill"
        case .tentative: "questionmark.circle.fill"
        case .needsAction: "circle.dotted"
        }
    }

    static func tint(_ response: AttendeeResponse) -> Color {
        switch response {
        case .accepted: Theme.Palette.accent
        case .declined: Theme.Palette.danger
        case .tentative: Theme.Palette.flag
        case .needsAction: Theme.Palette.textTertiary
        }
    }

    private static func word(_ response: AttendeeResponse) -> String {
        switch response {
        case .accepted: "Going"
        case .declined: "Declined"
        case .tentative: "Maybe"
        case .needsAction: "No answer yet"
        }
    }

    // MARK: - Pieces

    private func row(_ systemImage: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Image(systemName: systemImage)
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: 14)
                .accessibilityHidden(true)
            content().fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Only web links are opened: the address comes from the event, which anyone can send.
    private func link(_ text: String?) -> URL? {
        guard let url = text.flatMap(URL.init(string:)), url.scheme == "https" || url.scheme == "http" else { return nil }
        return url
    }

    /// "Weekly on Mon, Wed" for the first rule of a series; nil for a single event.
    static func repeats(_ lines: [String]) -> String? {
        guard let rule = lines.lazy.compactMap({ RecurrenceRule(parsing: $0) }).first else {
            return lines.isEmpty ? nil : "Repeats"
        }
        let every = rule.interval > 1
        var text = switch rule.frequency {
        case .daily: every ? "Every \(rule.interval) days" : "Daily"
        case .weekly: every ? "Every \(rule.interval) weeks" : "Weekly"
        case .monthly: every ? "Every \(rule.interval) months" : "Monthly"
        case .yearly: every ? "Every \(rule.interval) years" : "Yearly"
        }
        if rule.frequency == .weekly, !rule.byDay.isEmpty {
            let names = Calendar(identifier: .gregorian).shortWeekdaySymbols
            let days = rule.byDay.map(\.weekday).sorted { ($0 + 5) % 7 < ($1 + 5) % 7 }
            text += days == [2, 3, 4, 5, 6] ? " on weekdays" : " on " + days.map { names[$0 - 1] }.joined(separator: ", ")
        }
        return text
    }

    /// Descriptions come as HTML or as text. Tags are dropped, never rendered.
    static func plainText(_ notes: String) -> String {
        var text = notes.replacing(/(?i)<br\s*\/?>|<\/p>|<\/div>|<\/li>/, with: "\n")
        text = text.replacing(/<[^>]*>/, with: "")
        for (entity, character) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        return text.replacing(/\n{3,}/, with: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
