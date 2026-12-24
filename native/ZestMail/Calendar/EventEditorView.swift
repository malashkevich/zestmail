import SwiftUI
import ZestCore
import ZestStore

/// The sheet where an event is made or changed.
struct EventEditorView: View {
    let calendar: CalendarModel
    @Bindable var form: EventForm

    @FocusState private var isTitleFocused: Bool
    @State private var contentHeight: CGFloat = 0

    private static let labelWidth: CGFloat = 76
    private static let maxContentHeight: CGFloat = 640

    var body: some View {
        VStack(spacing: 0) {
            TextField("Title", text: $form.title, prompt: Text(form.isNew ? "New event" : "(No title)").foregroundStyle(Theme.Palette.textTertiary))
                .textFieldStyle(.plain)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.Palette.textPrimary)
                .focused($isTitleFocused)
                .padding(.horizontal, Theme.Space.xl)
                .frame(height: 56)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    times
                    row("Repeat") {
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            repeatPicker
                            if let day = form.newSeriesDay {
                                note("With “This and Following Events”, the new series goes by \(day.formatted(.dateTime.weekday(.wide).day().month(.wide))), the day this event was moved from.")
                            }
                        }
                    }
                    row("Calendar") { calendarPicker }
                    row("Reminder") {
                        ReminderPicker(selection: $form.reminders, defaults: calendar.calendar(form.calendar)?.defaultReminders ?? [],
                                       isAllDay: form.isAllDay, original: form.originalReminders)
                            .labelsHidden()
                            .fixedSize()
                    }
                    Hairline()
                    row("Location") { field("Location", "Room or address", text: $form.location) }
                    row("Guests") {
                        RecipientField(addresses: $form.guests, label: "Guests, separated by commas") { calendar.editor.suggestPeople(account, $0) }
                            // The tokens sit at the top of their field.
                            .offset(y: 2)
                            .modifier(FieldFrame())
                    }
                    if let times = calendar.editor.guestTimes, times.isShown {
                        row("") { GuestTimesView(calendar: calendar, times: times) }
                    }
                    row("") { checkbox(form.hadConference ? "Video call" : "Add Google Meet", $form.hasConference) }
                    row("Notes", alignment: .top) { notes }
                    row("") { checkbox("Show me as free", $form.isFree) }
                }
                .padding(.horizontal, Theme.Space.xl)
                .padding(.vertical, Theme.Space.l)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(contentHeight, Self.maxContentHeight))
            if let problem = form.problem { problemBar(problem) }
            Hairline()
            buttons
        }
        .font(Theme.Font.body)
        .foregroundStyle(Theme.Palette.textPrimary)
        .frame(width: 480)
        .background(Theme.Palette.card)
        .onAppear { isTitleFocused = true }
        .disabled(form.isSaving)
        .onChange(of: calendar.editor.guestTimes?.request, initial: true) { calendar.editor.guestTimes?.update() }
        // What was wrong may be right now.
        .onChange(of: form.time) { form.problem = nil }
        .onChange(of: form.guests) { form.problem = nil }
        .onChange(of: form.calendar) { form.problem = nil }
    }

    private var account: AccountID { calendar.calendar(form.calendar)?.account ?? calendar.editor.defaultCalendar?.account ?? AccountID(rawValue: 0) }

    // MARK: - Time

    private var times: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            row("") { checkbox("All day", $form.isAllDay) }
            row("Starts") { moment("Starts", $form.start) }
            row("Ends") { moment("Ends", $form.end) }
        }
        .environment(\.calendar, calendar.calendar)
        .environment(\.timeZone, calendar.zone)
    }

    private func moment(_ label: String, _ date: Binding<Date>) -> some View {
        HStack(spacing: Theme.Space.s) {
            DatePicker("\(label), date", selection: date, displayedComponents: .date)
                .datePickerStyle(.compact)
            if !form.isAllDay {
                DatePicker("\(label), time", selection: date, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.stepperField)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    private var repeatPicker: some View {
        Picker("Repeat", selection: $form.repeats) {
            ForEach(EventRepeat.allCases.filter { $0 != .custom || form.originalRepeats == .custom }) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .disabled(form.isLoneOccurrence)
        .help(form.isLoneOccurrence ? "You are invited to this event only, not to its series" : "")
    }

    // MARK: - Calendar

    private var calendarPicker: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Picker("Calendar", selection: $form.calendar) {
                ForEach(calendar.editor.editableGroups, id: \.account) { group in
                    Section(group.email) {
                        ForEach(group.calendars) { item in
                            CalendarLabel(item: item).tag(item.id)
                        }
                    }
                }
            }
            .labelsHidden()
            .fixedSize()
            if let transferNote { note(transferNote) }
        }
    }

    /// What else happens to an event that goes to another calendar.
    private var transferNote: String? {
        guard form.changesCalendar, let old = form.occurrence.flatMap({ calendar.calendar($0.calendar) }) else { return nil }
        var notes: [String] = []
        if form.isSeries { notes.append("The whole series moves, not only this event.") }
        if old.account != account {
            if form.hadGuests { notes.append("Guests are invited again from the other account.") }
            if form.hadConference { notes.append("The video call gets a new link.") }
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(Theme.Font.small)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Text

    private var notes: some View {
        TextEditor(text: $form.notes)
            .font(Theme.Font.body)
            .scrollContentBackground(.hidden)
            .frame(height: 84)
            // TextEditor insets its text by 5 on its own.
            .padding(.horizontal, -5)
            .modifier(FieldFrame())
            .accessibilityLabel("Notes")
    }

    private func field(_ label: String, _ prompt: String, text: Binding<String>) -> some View {
        TextField(label, text: text, prompt: Text(prompt).foregroundStyle(Theme.Palette.textTertiary))
            .textFieldStyle(.plain)
            .modifier(FieldFrame())
    }

    private struct FieldFrame: ViewModifier {
        func body(content: Content) -> some View {
            content
                .padding(.horizontal, Theme.Space.s)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(Theme.Palette.field))
        }
    }

    // MARK: - Pieces

    private func checkbox(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn).toggleStyle(.checkbox).tint(Theme.Palette.accent)
    }

    private func row(_ label: String, alignment: VerticalAlignment = .firstTextBaseline, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: alignment, spacing: Theme.Space.s) {
            Text(label)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
                .padding(.top, alignment == .top ? 6 : 0)
                .frame(width: Self.labelWidth, alignment: .leading)
                .accessibilityHidden(true)
            content()
            Spacer(minLength: 0)
        }
    }

    private func problemBar(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.Palette.flag)
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(Theme.Font.small)
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, Theme.Space.s)
        .background(Theme.Palette.sectionBar)
        .overlay(alignment: .top) { Hairline() }
        .accessibilityElement(children: .combine)
    }

    private var buttons: some View {
        HStack(spacing: Theme.Space.m) {
            Spacer(minLength: 0)
            Button("Cancel") { calendar.editor.cancelForm() }
                .buttonStyle(SubtleButtonStyle())
                .keyboardShortcut(.cancelAction)
                .help(ActionHint.text("Cancel", key: "Esc"))
            Button(form.isNew ? "Create" : "Save") { Task { await calendar.editor.save() } }
                .buttonStyle(ZestButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .help(ActionHint.text(form.isNew ? "Create" : "Save", key: "⌘⏎"))
        }
        .padding(.horizontal, Theme.Space.xl)
        .frame(height: 54)
    }
}

/// "Event moved" with a way back, at the bottom of the window like the banner after sending a message.
struct CalendarToast: View {
    let toast: CalendarEditor.Toast
    let undo: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            if toast.canUndo {
                Text(toast.text)
                Button("Undo", action: undo)
                    .buttonStyle(.plain)
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.Palette.zest)
                    .help(ActionHint.text("Undo", key: "⌘Z"))
            } else {
                Label(toast.text, systemImage: "checkmark")
            }
        }
        .toastFrame()
    }
}
