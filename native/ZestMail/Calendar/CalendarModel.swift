import AppKit
import Observation
import SwiftUI
import ZestCore
import ZestEngine
import ZestStore

/// The calendar section: one grid for the calendars of every account.
///
/// Events are read from the database for the days on the screen; one `CalendarEngine` per account keeps the
/// database up to date. The section exists whether or not it is on the screen, so that it opens already filled.
@Observable @MainActor
final class CalendarModel {
    enum Mode: String, CaseIterable, Identifiable {
        case day, week, month
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    enum Step { case previous, next }

    /// The hour the grid should bring into view. Every request is a new one: the user may have scrolled since the last.
    struct RevealedHour: Equatable {
        var hour: Int
        private let id = UUID()
        init(_ hour: Int) { self.hour = hour }
    }

    let store: Store
    /// The calendar of the system with the week starting on the day the user has chosen. Everything that draws weeks
    /// takes it from here.
    private(set) var calendar: Calendar
    @ObservationIgnored private let system: Calendar
    var zone: TimeZone { calendar.timeZone }

    /// The user's settings. A change is saved and takes effect at once.
    var preferences: CalendarPreferences {
        didSet {
            guard preferences != oldValue else { return }
            preferences.save(to: settings)
            if preferences.firstWeekday != oldValue.firstWeekday {
                calendar = preferences.firstWeekday.applied(to: system)
                // The columns under the mouse have moved.
                editor.resetDrag()
                watchOccurrences()
            }
            onPreferencesChange()
        }
    }
    /// For what lives outside the calendar section: the reminders.
    @ObservationIgnored var onPreferencesChange: () -> Void = {}

    var mode: Mode {
        didSet {
            guard mode != oldValue else { return }
            settings.set(mode.rawValue, forKey: Self.modeKey)
            editor.resetDrag()
            watchOccurrences()
        }
    }
    /// The start of the day the grid is built around.
    private(set) var anchor: Date
    private(set) var calendars: [CalendarInfo] = []
    private(set) var occurrences: [EventOccurrence] = []
    /// What the engine of each account is doing.
    private(set) var statuses: [AccountID: CalendarStatus] = [:]
    /// The event whose card is open.
    var selection: EventOccurrence.ID?
    /// How many invitations wait for an answer, in all accounts.
    private(set) var unansweredCount = 0
    /// For an event opened from elsewhere, or one being created.
    private(set) var revealedHour: RevealedHour?
    /// What the owner is to the events that have been on the screen.
    private var roles: [EventID: (role: EventRole, hasAnswer: Bool)] = [:]
    /// The server has refused an answer to an invitation; the text says why.
    @ObservationIgnored var onRefusedAnswer: (String) -> Void = { _ in }

    /// Creating, changing and deleting events.
    @ObservationIgnored private(set) lazy var editor = CalendarEditor(calendar: self)

    /// An event from a line of text.
    @ObservationIgnored private(set) lazy var quickAdd = QuickAddModel(calendar: self)
    @ObservationIgnored private(set) lazy var search = CalendarSearchModel(calendar: self)

    private let settings: UserDefaults
    @ObservationIgnored private var engines: [AccountID: CalendarEngine] = [:]
    @ObservationIgnored private var statusTasks: [AccountID: Task<Void, Never>] = [:]
    @ObservationIgnored private var calendarsTask: Task<Void, Never>?
    @ObservationIgnored private var occurrencesTask: Task<Void, Never>?
    @ObservationIgnored private var invitationsTask: Task<Void, Never>?
    @ObservationIgnored private var recountTask: Task<Void, Never>?
    @ObservationIgnored private var watched: DateInterval?

    private static let modeKey = "calendar.mode"

    init(store: Store, settings: UserDefaults, calendar: Calendar = .current, now: Date = Date()) {
        self.store = store
        self.settings = settings
        system = calendar
        let preferences = CalendarPreferences(from: settings)
        self.preferences = preferences
        self.calendar = preferences.firstWeekday.applied(to: calendar)
        mode = settings.string(forKey: Self.modeKey).flatMap(Mode.init) ?? .week
        anchor = calendar.startOfDay(for: now)
        calendarsTask = Task { [weak self] in
            do {
                for try await calendars in store.calendars().values {
                    guard let self, !Task.isCancelled else { return }
                    self.calendars = calendars
                }
            } catch {}
        }
        watchOccurrences()
        watchInvitations()
    }

    // MARK: - Accounts

    /// Starts keeping the account's calendars up to date. A repeated call replaces the backend: after a new sign-in
    /// the old one still works with the old permissions.
    /// - Parameter backend: nil means this account has no calendars.
    func attach(_ account: AccountID, backend: (any CalendarBackend)?) {
        detach(account)
        guard let backend else { return }
        let engine = CalendarEngine(store: store, account: account, backend: backend)
        engines[account] = engine
        statusTasks[account] = Task { [weak self] in
            for await status in engine.statuses() {
                guard let self, !Task.isCancelled else { return }
                let old = self.statuses[account]
                self.statuses[account] = status
                if let failure = status.lastWriteFailure, failure.id != old?.lastWriteFailure?.id {
                    self.editor.forgetEdits(failure.edits)
                    if failure.kind == .respond { self.onRefusedAnswer(EventText.failure(failure)) }
                }
                if old?.isSyncing == true, !status.isSyncing { self.recountInvitations() }
            }
        }
        Task { await engine.start() }
    }

    func detach(_ account: AccountID) {
        statusTasks.removeValue(forKey: account)?.cancel()
        statuses[account] = nil
        editor.forgetEdits(of: account)
        if let engine = engines.removeValue(forKey: account) { Task { await engine.stop() } }
    }

    func refresh() {
        for engine in engines.values { Task { await engine.refresh() } }
    }

    func engine(of account: AccountID) -> CalendarEngine? { engines[account] }

    /// Edits the servers have refused, as far as the user has not read about it yet.
    var refusedEdits: Set<UUID> { statuses.values.reduce(into: []) { $0.formUnion($1.lastWriteFailure?.edits ?? []) } }

    /// The user has read why an edit was not saved.
    func dismissWriteFailure(of account: AccountID) {
        guard let engine = engines[account] else { return }
        Task { await engine.clearWriteFailure() }
    }

    var hasAccounts: Bool { !engines.isEmpty }
    var isSyncing: Bool { statuses.values.contains(where: \.isSyncing) }
    /// Nothing has been loaded yet.
    var isLoading: Bool { calendars.isEmpty && statuses.values.contains { $0.lastSyncedAt == nil && $0.problem == nil } }
    var lastSyncedAt: Date? { statuses.values.compactMap(\.lastSyncedAt).min() }

    func problem(of account: AccountID) -> CalendarStatus.Problem? { statuses[account]?.problem }

    // MARK: - The days on the screen

    /// The starts of the days of the grid: one, a week, or six weeks around the month.
    var days: [Date] {
        switch mode {
        case .day: [anchor]
        case .week: (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: weekStart(of: anchor)) }
        case .month: (0..<42).compactMap { calendar.date(byAdding: .day, value: $0, to: weekStart(of: monthStart(of: anchor))) }
        }
    }

    var window: DateInterval {
        let days = days
        let first = days.first ?? anchor
        return DateInterval(start: first, end: calendar.date(byAdding: .day, value: 1, to: days.last ?? first) ?? first)
    }

    var title: String {
        switch mode {
        case .day:
            return anchor.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
        case .month:
            return anchor.formatted(.dateTime.month(.wide).year())
        case .week:
            let days = days
            guard let first = days.first, let last = days.last else { return "" }
            if calendar.isDate(first, equalTo: last, toGranularity: .month) { return first.formatted(.dateTime.month(.wide).year()) }
            let sameYear = calendar.isDate(first, equalTo: last, toGranularity: .year)
            return first.formatted(sameYear ? .dateTime.month(.abbreviated) : .dateTime.month(.abbreviated).year())
                + " – " + last.formatted(.dateTime.month(.abbreviated).year())
        }
    }

    func isToday(_ day: Date) -> Bool { calendar.isDateInToday(day) }
    func isInShownMonth(_ day: Date) -> Bool { calendar.isDate(day, equalTo: anchor, toGranularity: .month) }

    func weekStart(of date: Date) -> Date {
        let day = calendar.startOfDay(for: date)
        let back = (calendar.component(.weekday, from: day) - calendar.firstWeekday + 7) % 7
        return calendar.date(byAdding: .day, value: -back, to: day) ?? day
    }

    func monthStart(of date: Date) -> Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: date)) ?? date
    }

    func show(_ date: Date, mode: Mode? = nil) {
        anchor = calendar.startOfDay(for: date)
        if let mode { self.mode = mode }
        selection = nil
        revealedHour = nil
        editor.resetDrag()
        // The results of a search would hide the day that was asked for.
        search.close()
        watchOccurrences()
    }

    /// Goes to the day of the event and opens its card.
    func reveal(_ occurrence: EventOccurrence) async {
        if let target = calendar(occurrence.calendar), !target.isVisible { setVisible(target, true) }
        // A month may have no room for the event in its cell.
        show(occurrence.start, mode: mode == .month ? .day : nil)
        let day = anchor
        for _ in 0..<60 where !occurrences.contains(where: { $0.id == occurrence.id }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard anchor == day, occurrences.contains(where: { $0.id == occurrence.id }) else { return }
        if !occurrence.isAllDay { revealedHour = RevealedHour(calendar.component(.hour, from: occurrence.start)) }
        // The card points at the event, so the event has to be in its place first.
        try? await Task.sleep(for: .milliseconds(250))
        if anchor == day { selection = "\(occurrence.id)@\(occurrence.isAllDay ? "all-day" : "\(day.timeIntervalSince1970)")" }
    }

    /// Goes to a moment that may have no event yet.
    func reveal(_ date: Date) {
        show(date, mode: mode == .month ? .day : nil)
        revealedHour = RevealedHour(calendar.component(.hour, from: date))
    }

    /// Moves the grid only as far as it takes to see this time.
    func bringIntoView(_ time: EventTime) {
        let span = time.interval(in: zone)
        if span.start < window.start || span.start >= window.end { show(span.start) }
        guard !time.isAllDay, !editor.mouse.isInSight(span.start) else { return }
        revealedHour = RevealedHour(calendar.component(.hour, from: span.start))
    }

    func showToday() { show(Date()) }

    func step(_ step: Step) {
        let sign = step == .next ? 1 : -1
        let moved: Date? = switch mode {
        case .day: calendar.date(byAdding: .day, value: sign, to: anchor)
        case .week: calendar.date(byAdding: .day, value: 7 * sign, to: anchor)
        case .month: calendar.date(byAdding: .month, value: sign, to: monthStart(of: anchor))
        }
        if let moved { show(moved) }
    }

    /// Events that touch this day, as the grid shows them.
    func occurrences(on day: Date) -> [EventOccurrence] {
        let end = calendar.date(byAdding: .day, value: 1, to: day) ?? day
        return occurrences.filter { $0.start < end && ($0.end > day || $0.start >= day) }
    }

    private func watchOccurrences() {
        let window = window
        guard window != watched else { return }
        watched = window
        occurrencesTask?.cancel()
        let store = store, zone = zone
        // What is on the screen stays until the new days are read: a blank grid in between would flicker.
        occurrencesTask = Task { [weak self] in
            do {
                for try await found in store.occurrences(in: window, zone: zone).values {
                    guard let self, !Task.isCancelled else { return }
                    self.occurrences = found
                    self.editor.occurrencesChanged(found)
                    await self.learnRoles(in: found)
                }
            } catch {}
        }
    }

    // MARK: - Invitations

    /// For the menus of the events; nil until it is read. The card and the edits themselves ask the database.
    func knownRole(of occurrence: EventOccurrence) -> EventRole? {
        roles[occurrence.event].flatMap { $0.hasAnswer == (occurrence.myResponse != nil) ? $0.role : nil }
    }

    /// nil: the event is gone.
    func role(of occurrence: EventOccurrence) -> EventRole? {
        knownRole(of: occurrence) ?? ((try? store.eventDetails(occurrence.event).fetchNow()) ?? nil).map(EventRole.init)
    }

    /// An event keeps its organizer, so it is read once. Whether the owner is invited can change with the guest list.
    private func learnRoles(in occurrences: [EventOccurrence]) async {
        var found: [EventID: (role: EventRole, hasAnswer: Bool)] = [:]
        for occurrence in occurrences where found[occurrence.event] == nil && knownRole(of: occurrence) == nil {
            guard let details = (try? await store.eventDetails(occurrence.event).fetch()) ?? nil else { continue }
            found[occurrence.event] = (EventRole(details), occurrence.myResponse != nil)
        }
        if !found.isEmpty { roles.merge(found) { $1 } }
    }

    private func watchInvitations() {
        let store = store
        invitationsTask = Task { [weak self] in
            do {
                for try await count in store.unansweredInvitationCount().values {
                    guard let self, !Task.isCancelled else { return }
                    if count != self.unansweredCount { self.unansweredCount = count }
                }
            } catch {}
        }
        // The database does not report that an event has passed.
        recountTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(180))
                guard let self else { return }
                self.recountInvitations()
            }
        }
    }

    private func recountInvitations() {
        Task {
            guard let count = try? await store.unansweredInvitationCount().fetch(), count != unansweredCount else { return }
            unansweredCount = count
        }
    }

    // MARK: - Calendars

    func calendar(_ id: CalendarID) -> CalendarInfo? { calendars.first { $0.id == id } }

    /// Calendars under the address of their account, in the order of the accounts.
    var calendarGroups: [(account: AccountID, email: String, calendars: [CalendarInfo])] {
        var groups: [(account: AccountID, email: String, calendars: [CalendarInfo])] = []
        for calendar in calendars {
            if let index = groups.firstIndex(where: { $0.account == calendar.account }) { groups[index].calendars.append(calendar) }
            else { groups.append((calendar.account, calendar.accountEmail, [calendar])) }
        }
        return groups
    }

    func color(of id: CalendarID) -> Color {
        guard let calendar = calendar(id) else { return Theme.Palette.accent }
        return Self.color(of: calendar)
    }

    /// The calendar's own colour; one without a colour gets a stable one from the label family.
    static func color(of calendar: CalendarInfo) -> Color {
        if let hex = calendar.colorHex?.dropFirst(), hex.count == 6, let value = UInt32(hex, radix: 16) { return Color(hex: value) }
        return Theme.tint(forName: calendar.accountEmail + calendar.name)
    }

    func setVisible(_ calendar: CalendarInfo, _ isVisible: Bool) {
        let store = store
        Task { try? await store.setCalendarVisible(calendar.id, isVisible) }
    }

    // MARK: - Keys

    /// The event whose card is open. `selection` also says where on the grid it was opened.
    var selectedOccurrence: EventOccurrence? {
        guard let selection else { return nil }
        return occurrences.first { selection.hasPrefix($0.id + "@") }
    }

    /// Y, M, N.
    private static let answers: [UInt16: AttendeeResponse] = [16: .accepted, 46: .tentative, 45: .declined]

    /// ⌘Z in the mail takes back an answer to an invitation while its banner is there.
    func handleUndoKey(_ event: NSEvent) -> Bool {
        guard let window = event.window, window.isKeyWindow else { return false }
        return handleUndoKey(event, in: window)
    }

    func handleUndoKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.keyCode == 6, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command, !event.isARepeat,
              window.isMailWindow, window.attachedSheet == nil, !(window.firstResponder is NSText), editor.toast?.canUndo == true else { return false }
        Task { await editor.undo() }
        return true
    }

    /// A key press while the calendar is on the screen. true means it has been handled.
    func handleKey(_ event: NSEvent) -> Bool {
        guard let window = event.window, window.isKeyWindow else { return false }
        return handleKey(event, in: window)
    }

    func handleKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        // An open card is a window of its own and may take the keys; they mean the same there.
        let isCard = selection != nil && window.sheetParent == nil && window.parent?.isMailWindow == true
        guard window.isMailWindow || isCard, window.attachedSheet == nil, window.parent?.attachedSheet == nil else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // From a text field too: the quick add may have the cursor.
        if event.keyCode == 3, modifiers == .command, !editor.isDragging {   // ⌘F
            search.focus()
            return true
        }
        guard !(window.firstResponder is NSText) else { return false }
        if search.isActive, handleSearchKey(event.keyCode, modifiers) { return true }
        if editor.isDragging {
            // Nothing else may happen under the mouse.
            if event.keyCode == 53 { _ = editor.cancelDrag() }
            return modifiers.isEmpty
        }
        // On the card of an invitation the keys answer it; M is the month again when the card is closed.
        if modifiers.isEmpty, !event.isARepeat, let response = Self.answers[event.keyCode], let selectedOccurrence,
           role(of: selectedOccurrence)?.isInvited == true {
            Task { await editor.respond(to: selectedOccurrence, response) }
            return true
        }
        switch (event.keyCode, modifiers) {
        case (17, []): showToday()                // T
        case (2, []): mode = .day                 // D
        case (13, []): mode = .week               // W
        case (46, []): mode = .month              // M
        case (123, []), (40, []): step(.previous) // ←, K
        case (124, []), (38, []): step(.next)     // →, J
        case (53, []) where selection != nil: selection = nil   // Esc
        case (53, []) where quickAdd.isOpen: quickAdd.close()
        // The menu has it too, for when another window has the keyboard.
        case (45, .command) where !event.isARepeat && editor.canCreate: editor.newEvent()   // ⌘N
        case (6, .command) where !event.isARepeat && editor.canUndo: Task { await editor.undo() }   // ⌘Z
        case (36, []) where !event.isARepeat, (76, []) where !event.isARepeat:   // ⏎
            guard let selectedOccurrence, editor.canEdit(selectedOccurrence) else { return false }
            Task { await editor.edit(selectedOccurrence) }
        case (51, []) where !event.isARepeat, (117, []) where !event.isARepeat:  // ⌫, ⌦
            guard let selectedOccurrence, editor.canEdit(selectedOccurrence) else { return false }
            Task { await editor.delete(selectedOccurrence) }
        default: return false
        }
        return true
    }

    /// The results are on the screen, but the cursor is not in the field.
    private func handleSearchKey(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags) -> Bool {
        switch (code, modifiers) {
        case (125, []): search.moveSelection(1)     // ↓
        case (126, []): search.moveSelection(-1)    // ↑
        case (36, []), (76, []): search.openSelected()
        case (53, []): search.close()
        default: return false
        }
        return true
    }
}

/// What the owner of the account is to an event, apart from what its calendar allows.
struct EventRole: Equatable {
    /// Everything about the event can be changed. Otherwise nothing but the owner's answer.
    var isOrganizedHere: Bool
    /// Someone else's event that the owner can answer. In a colleague's shared calendar it is the colleague who is invited.
    var isInvited: Bool

    init(_ details: EventDetails) {
        let calendar = details.calendar
        isOrganizedHere = details.isOrganizedHere
        isInvited = !details.isOrganizedHere && calendar.canEdit && details.attendees.contains {
            $0.isSelf && (calendar.isPrimary || $0.email.lowercased() == calendar.accountEmail.lowercased())
        }
    }
}
