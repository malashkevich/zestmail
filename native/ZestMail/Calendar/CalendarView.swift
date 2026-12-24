import SwiftUI
import ZestCore
import ZestEngine
import ZestStore

/// The calendar section: everything to the right of the sidebar.
struct CalendarView: View {
    let model: AppModel
    let calendar: CalendarModel

    var body: some View {
        VStack(spacing: 0) {
            CalendarHeader(calendar: calendar, search: calendar.search)
            Hairline()
            if calendar.quickAdd.isOpen {
                QuickAddBar(calendar: calendar, quickAdd: calendar.quickAdd)
                Hairline()
            }
            ForEach(notices) { notice in
                AccessNotice(text: notice.text, action: notice.action)
                Hairline()
            }
            Group {
                if !calendar.hasAccounts {
                    StateMessage(systemImage: "calendar", title: "No Calendars",
                                 message: "Calendars come with a Google account. Add one from the account menu.")
                } else {
                    ZStack {
                        // Stays under the results of a search, scrolled as it was.
                        Group {
                            switch calendar.mode {
                            case .day, .week: TimeGridView(calendar: calendar)
                            case .month: MonthGridView(calendar: calendar)
                            }
                        }
                        .accessibilityHidden(calendar.search.isActive)
                        if calendar.search.isActive { CalendarSearchResults(calendar: calendar, search: calendar.search) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.Palette.card)
        // At the bottom: the top may be taken by the bars of `notices`.
        .overlay(alignment: .bottom) {
            if let notice = calendar.editor.notice {
                NoticeBanner(text: notice)
                    .frame(maxWidth: 460)
                    .padding(.bottom, Theme.Space.l)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: calendar.editor.notice)
        .sheet(item: Bindable(calendar.editor).form) { EventEditorView(calendar: calendar, form: $0) }
    }

    private struct Notice: Identifiable {
        var id: String
        var text: String
        var action: (title: String, run: () -> Void)?
    }

    private var notices: [Notice] { failureNotices + accessNotices }

    /// Edits the server has refused. They are already taken back on the grid.
    private var failureNotices: [Notice] {
        model.sessions.compactMap { session in
            guard let failure = calendar.statuses[session.accountID]?.lastWriteFailure else { return nil }
            return Notice(id: failure.id.uuidString, text: EventText.failure(failure),
                          action: ("Dismiss", { calendar.dismissWriteFailure(of: session.accountID) }))
        }
    }

    /// Accounts whose calendars cannot be read, and what to do about it.
    private var accessNotices: [Notice] {
        model.sessions.compactMap { session in
            switch calendar.problem(of: session.accountID) {
            case .accessNeeded:
                Notice(id: "access-\(session.accountID)", text: "\(session.name.text) is signed in without access to its calendar.",
                       action: ("Grant Access", { model.signInAgain(to: session) }))
            case .signInNeeded:
                Notice(id: "access-\(session.accountID)", text: "Sign in to \(session.name.text) again to update its calendar.",
                       action: ("Sign In", { model.signInAgain(to: session) }))
            case let .unavailable(reason):
                Notice(id: "access-\(session.accountID)", text: "The calendar of \(session.name.text) is unavailable. \(reason)")
            case .offline, .failed, nil:
                nil
            }
        }
    }
}

private struct AccessNotice: View {
    let text: String
    let action: (title: String, run: () -> Void)?

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Theme.Font.icon)
                .foregroundStyle(Theme.Palette.flag)
            Text(text)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(2)
            Spacer(minLength: Theme.Space.s)
            if let action {
                Button(action.title, action: action.run).buttonStyle(SubtleButtonStyle())
            }
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, Theme.Space.s)
        .background(Theme.Palette.sectionBar)
    }
}

/// The bar above the grid: where we are, how to move, which view, search and new events. In a narrow window search is a
/// button; the field then takes the place of the title while it is in use.
private struct CalendarHeader: View {
    let calendar: CalendarModel
    let search: CalendarSearchModel

    @State private var width: CGFloat = 0

    private static let wide: CGFloat = 920

    var body: some View {
        let isWide = width >= Self.wide, isSearchOpen = search.isExpanded || search.isActive
        HStack(spacing: Theme.Space.s) {
            if isWide || !isSearchOpen { place }
            if isWide || isSearchOpen {
                if isWide { Spacer(minLength: Theme.Space.s) }
                CalendarSearchField(search: search)
                    .frame(minWidth: 130, maxWidth: isWide ? 210 : .infinity)
            } else {
                Spacer(minLength: Theme.Space.xs)
                PlainIconButton(systemImage: "magnifyingglass", help: ActionHint.text("Search Events", key: "⌘F")) { search.focus() }
            }
            if calendar.isSyncing {
                ProgressView().controlSize(.mini).frame(width: 24, height: 24)
            } else {
                PlainIconButton(systemImage: "arrow.clockwise", help: ActionHint.text("Refresh", key: "⌘R")) { calendar.refresh() }
            }
            ModePicker(mode: Binding(get: { calendar.mode }, set: {
                // The same view again means the user wants the grid back.
                search.close()
                calendar.mode = $0
            }))
            PlainIconButton(systemImage: "text.badge.plus", help: ActionHint.text("Quick Add", key: "⇧⌘N"),
                            tint: calendar.quickAdd.isOpen ? Theme.Palette.accent : Theme.Palette.textSecondary) {
                if calendar.quickAdd.isOpen { calendar.quickAdd.close() } else { calendar.quickAdd.open() }
            }
            newEvent(isWide: isWide)
        }
        .padding(.horizontal, Theme.Space.l)
        .frame(height: Theme.Layout.headerHeight)
        .background(WindowDragArea())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    @ViewBuilder
    private var place: some View {
        Button("Today") { calendar.showToday() }
            .buttonStyle(SubtleButtonStyle())
            .help(ActionHint.text("Today", key: "T"))
            .fixedSize()
        HStack(spacing: 0) {
            PlainIconButton(systemImage: "chevron.left", help: ActionHint.text("Previous", key: "←")) { calendar.step(.previous) }
            PlainIconButton(systemImage: "chevron.right", help: ActionHint.text("Next", key: "→")) { calendar.step(.next) }
        }
        Text(calendar.title)
            .font(Theme.Font.conversationTitle)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(1)
            .padding(.leading, Theme.Space.xs)
            .layoutPriority(1)
    }

    private func newEvent(isWide: Bool) -> some View {
        Button { calendar.editor.newEvent() } label: {
            if isWide { Label("New Event", systemImage: "plus") } else { Image(systemName: "plus") }
        }
        .buttonStyle(ZestButtonStyle())
        .fixedSize()
        .disabled(!calendar.editor.canCreate)
        .opacity(calendar.editor.canCreate ? 1 : 0.5)
        .help(ActionHint.text("New Event", key: "⌘N"))
        .accessibilityLabel("New Event")
    }
}

private struct ModePicker: View {
    @Binding var mode: CalendarModel.Mode

    var body: some View {
        HStack(spacing: 2) {
            ForEach(CalendarModel.Mode.allCases) { item in
                Button { mode = item } label: {
                    Text(item.title)
                        .font(Theme.Font.smallMedium)
                        .foregroundStyle(mode == item ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.small)
                            .fill(mode == item ? Theme.Palette.control : .clear)
                            .shadow(color: mode == item ? Theme.Palette.shadow : .clear, radius: 1, y: 0.5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(ActionHint.text(item.title, key: String(item.title.prefix(1))))
                .accessibilityAddTraits(mode == item ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.field))
    }
}

// MARK: - An event on the grid

/// How an event looks wherever it is drawn: its calendar's colour, and how the owner answered.
struct EventLook {
    var color: Color
    var response: AttendeeResponse?
    var isPast: Bool

    /// An invitation that is still waiting for an answer is an outline; an accepted event is filled.
    var isOutlined: Bool { response == .needsAction }
    var isDeclined: Bool { response == .declined }
    var fill: Color { color.opacity(isOutlined ? 0 : response == .tentative ? 0.12 : 0.2) }
    var opacity: Double { isDeclined ? 0.45 : isPast ? 0.62 : 1 }
}

extension CalendarModel {
    func look(of occurrence: EventOccurrence, now: Date = Date()) -> EventLook {
        EventLook(color: color(of: occurrence.calendar), response: occurrence.myResponse, isPast: occurrence.end <= now)
    }

    /// The card of this event is open at this place. An event can be drawn in several places (a few days, a few
    /// weeks of the month): `place` tells them apart so that only one card opens.
    func cardBinding(_ occurrence: EventOccurrence, place: String) -> Binding<Bool> {
        let key = occurrence.id + "@" + place
        return Binding(get: { self.selection == key }, set: { isOpen in
            if isOpen { self.selection = key } else if self.selection == key { self.selection = nil }
        })
    }
}

enum EventText {
    static func title(_ occurrence: EventOccurrence) -> String { occurrence.title.isEmpty ? "(No title)" : occurrence.title }

    static func time(_ date: Date) -> String { date.formatted(.dateTime.hour().minute()) }

    /// The day and the hours in words. The days of a longer event are shown from the first to the last.
    /// - Parameter showsOtherYear: names the year unless it is the present one.
    static func when(_ time: EventTime, _ calendar: Calendar = .current, showsOtherYear: Bool = false) -> String {
        let span = time.interval(in: calendar.timeZone)
        var day = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
        if showsOtherYear, !calendar.isDate(span.start, equalTo: Date(), toGranularity: .year) { day = day.year() }
        if time.isAllDay {
            let last = calendar.date(byAdding: .day, value: -1, to: span.end) ?? span.start
            return last > span.start ? "\(span.start.formatted(day)) – \(last.formatted(day))" : span.start.formatted(day)
        }
        if calendar.isDate(span.start, inSameDayAs: span.end) {
            return "\(span.start.formatted(day)) · \(self.time(span.start)) – \(self.time(span.end))"
        }
        let full = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()
        return "\(span.start.formatted(full)) – \(span.end.formatted(full))"
    }

    static func name(_ calendar: CalendarInfo) -> String {
        calendar.isPrimary && calendar.name == calendar.accountEmail ? "My calendar" : calendar.name
    }

    /// What the server has refused.
    static func failure(_ failure: CalendarWriteFailure) -> String {
        let event = failure.eventTitle.isEmpty ? "the event" : "“\(failure.eventTitle)”"
        let what = switch failure.kind {
        case .delete: "delete"
        case .move: "move"
        case .respond: "send your answer to"
        case .create, .update, .undo: "save"
        }
        return "Couldn’t \(what) \(event): \(failure.message)"
    }

    static func span(_ occurrence: EventOccurrence) -> String { "\(time(occurrence.start)) – \(time(occurrence.end))" }
}

/// A block in a day column or a bar in the all-day strip.
struct EventBlock: View {
    let calendar: CalendarModel
    let occurrence: EventOccurrence
    let place: String
    /// Enough height for a second line.
    var showsTime = true
    var isBar = false

    @State private var isHovered = false

    var body: some View {
        let look = calendar.look(of: occurrence)
        let isOpen = calendar.cardBinding(occurrence, place: place)
        Button { isOpen.wrappedValue = true } label: {
            HStack(alignment: .top, spacing: 0) {
                RoundedRectangle(cornerRadius: 1.5).fill(look.color).frame(width: 3)
                    .padding(.vertical, isBar ? 3 : 2)
                    .padding(.leading, 2)
                VStack(alignment: .leading, spacing: 0) {
                    Text(EventText.title(occurrence))
                        .font(Theme.Font.smallMedium)
                        .strikethrough(look.isDeclined)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(showsTime || isBar ? 1 : 2)
                    if showsTime, !isBar {
                        Text(EventText.span(occurrence) + (occurrence.location.map { " · \($0)" } ?? ""))
                            .font(Theme.Font.caption)
                            .monospacedDigit()
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 5)
                .padding(.trailing, 3)
                .padding(.top, isBar ? 2 : 2)
                Spacer(minLength: 0)
                if occurrence.conferenceURL != nil, !isBar {
                    Image(systemName: "video.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(look.color)
                        .padding(.top, 5)
                        .padding(.trailing, 5)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // The opaque layer underneath keeps grid lines and neighbours from showing through the tint.
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(look.fill))
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(Theme.Palette.card))
            .overlay {
                if look.isOutlined {
                    RoundedRectangle(cornerRadius: Theme.Radius.small)
                        .strokeBorder(look.color, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                } else if isHovered || isOpen.wrappedValue {
                    RoundedRectangle(cornerRadius: Theme.Radius.small).strokeBorder(look.color.opacity(0.7), lineWidth: 1)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small))
            .opacity(look.opacity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(calendar.editor.draggedID == occurrence.id && !isBar ? 0.4 : 1)
        .onHover { isHovered = $0 }
        .popover(isPresented: isOpen, arrowEdge: .trailing) { EventCard(calendar: calendar, occurrence: occurrence) }
        .accessibilityLabel("\(EventText.title(occurrence)), \(occurrence.isAllDay ? "all day" : EventText.span(occurrence))")
        .contextMenu { EventActions(calendar: calendar, occurrence: occurrence) }
        .accessibilityActions { EventActions(calendar: calendar, occurrence: occurrence) }
    }
}

/// What can be done with an event without opening it: the context menu, and the actions of VoiceOver.
struct EventActions: View {
    let calendar: CalendarModel
    let occurrence: EventOccurrence

    var body: some View {
        let editor = calendar.editor, role = calendar.knownRole(of: occurrence)
        if role?.isInvited == true {
            answer("Accept", .accepted)
            answer("Maybe", .tentative)
            answer("Decline", .declined)
            Divider()
        }
        if editor.canEdit(occurrence) {
            if role?.isOrganizedHere != false {
                Button("Edit") { Task { await editor.edit(occurrence) } }
            }
            Button("Delete") { Task { await editor.delete(occurrence) } }
        }
    }

    private func answer(_ title: String, _ response: AttendeeResponse) -> some View {
        Toggle(title, isOn: Binding(get: { occurrence.myResponse == response }, set: { _ in
            Task { await calendar.editor.respond(to: occurrence, response) }
        }))
    }
}

/// An event in the place it is being dragged to, or a new one while its editor is open.
struct EventGhost: View {
    let calendar: CalendarModel
    let preview: CalendarEditor.Preview
    /// Enough height for a second line.
    var showsTime = true

    var body: some View {
        let color = preview.calendar.map(calendar.color(of:)) ?? Theme.Palette.accent
        let time = "\(EventText.time(preview.start)) – \(EventText.time(preview.end))"
        VStack(alignment: .leading, spacing: 0) {
            Text(showsTime || preview.isAllDay ? preview.title : "\(EventText.time(preview.start)) \(preview.title)")
                .font(Theme.Font.smallMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
            if showsTime, !preview.isAllDay {
                Text(time).font(Theme.Font.caption).monospacedDigit().foregroundStyle(Theme.Palette.textSecondary)
            }
        }
        .lineLimit(1)
        .padding(.leading, 10)
        .padding(.trailing, 3)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(color.opacity(0.32)))
        .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(Theme.Palette.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small).strokeBorder(color, lineWidth: 1.5))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small))
        .shadow(color: Theme.Palette.shadow, radius: 5, y: 2)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
