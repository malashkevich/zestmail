import SwiftUI
import ZestCore
import ZestStore

/// Choosing a moment in the future: ready ones, typed in words, or from a calendar. The same for snoozing, reminders and
/// sending later.
struct LaterPickerView: View {
    struct Choice: Identifiable {
        var title: String
        var systemImage: String
        var date: Date
        var id: String { title }
    }

    let prompt: String
    let choices: [Choice]
    let times: LaterTimes
    /// Something that is not a moment: "Return to Inbox Now", "Don’t Remind".
    var extra: (title: String, systemImage: String, action: () -> Void)?
    /// What has to be known about how it works.
    var note = LaterPickerView.note
    let choose: (Date) -> Void
    let cancel: () -> Void

    static let note = "Works while \(Brand.name) is running. Anything missed is caught up with when you open it."

    /// The choice that Return takes.
    var initial = 0

    @State private var text = ""
    @State private var highlighted = 0
    @State private var isPicking = false
    @State private var picked = Date()
    @FocusState private var isFocused: Bool

    /// Rows for the arrow keys: the typed date, or the choices, the extra one and "pick".
    private var typed: Date? { times.parse(text, now: Date()) }
    private var isTyping: Bool { !text.allSatisfy(\.isWhitespace) }
    private var count: Int { isTyping ? 1 : choices.count + (extra == nil ? 0 : 1) + 1 }

    var body: some View {
        VStack(spacing: 0) {
            TextField("When", text: $text, prompt: Text(prompt).foregroundStyle(Theme.Palette.textTertiary))
                .textFieldStyle(.plain)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, 9)
                .fieldChrome(isFocused: isFocused)
                .padding(Theme.Space.s)
                .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, count - 1); return .handled }
                .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
                .onKeyPress(.escape) { cancel(); return .handled }
                .onKeyPress(.return) { submit(); return .handled }
                .onChange(of: text) { highlighted = 0 }
            Hairline()
            VStack(spacing: 0) {
                if isTyping {
                    if let typed {
                        row(0, MailFormat.readerDate(typed), "calendar") { choose(typed) }
                    } else {
                        Text("Try “tomorrow 9am” or «в пятницу утром»")
                            .font(Theme.Font.small)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .frame(height: 28)
                    }
                } else {
                    ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                        row(index, choice.title, choice.systemImage, detail: MailFormat.laterDate(choice.date)) { choose(choice.date) }
                    }
                    if let extra { row(choices.count, extra.title, extra.systemImage, action: extra.action) }
                    row(count - 1, "Pick Date and Time…", "calendar.badge.clock") { showCalendar() }
                }
            }
            .padding(5)
            if isPicking, !isTyping { calendar.transition(.asymmetric(insertion: .opacity, removal: .identity)) }
            Hairline()
            Text(note)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Space.m)
                .padding(.vertical, Theme.Space.s)
        }
        .frame(width: 280)
        // The fill is larger than the content so that the arrow is opaque too.
        .background(Theme.Palette.control.padding(-80))
        .onAppear {
            isFocused = true
            highlighted = initial
        }
    }

    private func submit() {
        if isTyping {
            if let typed { choose(typed) }
        } else if choices.indices.contains(highlighted) {
            choose(choices[highlighted].date)
        } else if let extra, highlighted == choices.count {
            extra.action()
        } else if isPicking {
            choosePicked()
        } else {
            showCalendar()
        }
    }

    private func showCalendar() {
        if !isPicking { picked = choices.last?.date ?? Date().addingTimeInterval(86400) }
        withMotion(Motion.standard) { isPicking.toggle() }
    }

    private func choosePicked() { if picked > Date() { choose(picked) } }

    private var calendar: some View {
        VStack(spacing: Theme.Space.s) {
            DatePicker("Date", selection: $picked, in: Date()..., displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
            HStack {
                DatePicker("Time", selection: $picked, displayedComponents: .hourAndMinute)
                    .labelsHidden()
                Spacer()
                Button("Set") { choosePicked() }
                    .buttonStyle(SubtleButtonStyle())
                    .disabled(picked <= Date())
            }
        }
        .tint(Theme.Palette.accent)
        .padding(.horizontal, Theme.Space.m)
        .padding(.bottom, Theme.Space.m)
    }

    private func row(_ index: Int, _ title: String, _ systemImage: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.s) {
                Image(systemName: systemImage)
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 16)
                Text(title)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Space.s)
                if let detail {
                    Text(detail)
                        .font(Theme.Font.meta)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.horizontal, Theme.Space.s)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(highlighted == index ? Theme.Palette.accentSoft : .clear)
                .pointerMotion(Motion.quick, value: highlighted == index))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { highlighted = index } }
    }
}

extension LaterTimes {
    /// By the user's settings. The first day of the week is the calendar's.
    @MainActor
    init(_ preferences: PreferencesModel) {
        self.init(calendar: preferences.calendar, morningHour: preferences.value.morningHour, weekendDay: preferences.value.weekendDay)
    }

    func snoozeChoices(now: Date = Date()) -> [LaterPickerView.Choice] { snooze(now: now).map(choice) }
    func sendChoices(now: Date = Date()) -> [LaterPickerView.Choice] { send(now: now).map(choice) }

    private func choice(_ preset: Preset) -> LaterPickerView.Choice {
        switch preset.kind {
        case .hour: .init(title: "In an Hour", systemImage: "clock", date: preset.date)
        case .today: .init(title: "Later Today", systemImage: "clock", date: preset.date)
        case .tomorrow: .init(title: "Tomorrow Morning", systemImage: "sun.max", date: preset.date)
        case .weekend: .init(title: "This Weekend", systemImage: "sofa", date: preset.date)
        case .week: .init(title: "Next Week", systemImage: "arrow.right.to.line", date: preset.date)
        }
    }

    /// The usual period of the settings is marked.
    func reminderChoices(usual: Int, now: Date = Date()) -> [LaterPickerView.Choice] {
        AppPreferences.reminderPeriods.map { days in
            .init(title: Self.period(days), systemImage: days == usual ? "bell.badge" : "bell", date: after(days: days, now: now))
        }
    }

    static func period(_ days: Int) -> String { days == 1 ? "In 1 Day" : days == 7 ? "In 1 Week" : "In \(days) Days" }
}

/// The popover for a conversation, opened by a key, from the toolbar or from a row.
struct LaterRequest: Equatable {
    enum Kind { case snooze, remind }
    var kind: Kind
    var anchor: MailboxPicker.Anchor
    var messages: [MessageID]
    /// How many there are, if `messages` has all their messages.
    var conversations: Int?
    /// They are snoozed already: can return at once.
    var isSnoozed = false
}

extension View {
    /// The popover opened from this place, see `MailSession.pickLater`.
    func laterPicker(_ session: MailSession, at anchor: MailboxPicker.Anchor, edge: Edge = .bottom) -> some View {
        let request = session.laterRequest.flatMap { $0.anchor == anchor ? $0 : nil }
        return popover(isPresented: Binding { request != nil } set: { if !$0, session.laterRequest == request { session.laterRequest = nil } },
                       arrowEdge: edge) {
            if let request { LaterRequestView(session: session, request: request) }
        }
    }
}

private struct LaterRequestView: View {
    let session: MailSession
    let request: LaterRequest

    var body: some View {
        let times = LaterTimes(session.preferences), close = { session.laterRequest = nil }
        switch request.kind {
        case .snooze:
            LaterPickerView(prompt: "Snooze until…", choices: times.snoozeChoices(), times: times,
                            extra: request.isSnoozed ? ("Return to Inbox Now", "tray.and.arrow.down", { close(); session.unsnooze(request.messages, conversations: request.conversations) }) : nil,
                            choose: { close(); session.snooze(request.messages, until: $0, conversations: request.conversations) }, cancel: close)
        case .remind:
            LaterPickerView(prompt: "Remind if no reply…", choices: times.reminderChoices(usual: session.preferences.value.reminderDays), times: times,
                            choose: { close(); session.remind(request.messages, at: $0) }, cancel: close,
                            initial: AppPreferences.reminderPeriods.firstIndex(of: session.preferences.value.reminderDays) ?? 0)
        }
    }
}
