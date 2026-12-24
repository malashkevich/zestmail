import AppKit
import Observation
import SwiftUI
import ZestCore
import ZestEngine
import ZestStore

/// Everything that changes the calendar: the editor sheet, dragging, deleting, the questions asked before a change
/// and taking it back. The views only report what the user did.
@Observable @MainActor
final class CalendarEditor {
    /// An event being drawn, moved or resized with the mouse. The grid shows it in its new place, the database does
    /// not know yet.
    struct Drag: Equatable {
        enum Kind { case draw, move, resize }
        var kind: Kind
        /// nil while a new event is being drawn.
        var occurrence: EventOccurrence?
        var time: EventTime
        /// The mouse is released: the change is being saved, or a question about it is on the screen.
        var isDropped = false
    }

    /// What the grid draws on top of the events.
    struct Preview: Equatable {
        var title: String
        var calendar: CalendarID?
        var start: Date
        var end: Date
        var isAllDay: Bool
    }

    struct Toast: Equatable, Identifiable {
        let id = UUID()
        var text: String
        /// What its button takes back: an `Action`. nil: nothing.
        var action: UUID?
        var canUndo: Bool { action != nil }
    }

    /// What the user did in one go: a few edits, if an event was changed and moved to another calendar.
    private struct Action {
        let id = UUID()
        var edits: [(account: AccountID, undo: CalendarUndo)]
    }

    enum Change {
        case update, move, delete, respond
        /// The event also goes to another calendar.
        case updateAndTransfer
    }

    /// The open editor.
    var form: EventForm? {
        didSet {
            guard form !== oldValue else { return }
            guestTimes?.stop()
            // A closed sheet keeps what it shows until it has slid away.
            if let form { guestTimes = GuestTimesModel(form: form, calendar: calendar) }
        }
    }
    /// When the guests in the editor are busy.
    private(set) var guestTimes: GuestTimesModel?
    private(set) var drag: Drag? {
        didSet { if drag?.occurrence?.id != draggedID { draggedID = drag?.occurrence?.id } }
    }
    /// Apart from `drag`, so that the other events are not redrawn on every step of the mouse.
    private(set) var draggedID: EventOccurrence.ID?
    private(set) var toast: Toast?
    /// A short message: an edit made without the editor could not be done.
    private(set) var notice: String?

    /// Asks the user something; the index of the chosen button, nil after Cancel. Replaceable for checks.
    @ObservationIgnored var ask: (Question) async -> Int? = { await $0.ask() }

    /// The account on the screen: new events go to its calendar.
    @ObservationIgnored var accountOnScreen: () -> AccountID? = { nil }
    /// People to suggest as guests.
    @ObservationIgnored var suggestPeople: (AccountID, String) -> [EmailAddress] = { _, _ in [] }

    @ObservationIgnored private unowned let calendar: CalendarModel
    /// The mouse over the day and week views.
    @ObservationIgnored private(set) lazy var mouse = GridDrag(editor: self, calendar: calendar)
    /// The latest actions, for ⌘Z.
    @ObservationIgnored private var history: [Action] = []
    /// Esc was pressed, but the mouse is still down.
    @ObservationIgnored private var isIgnoringDrag = false
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// Everything on the grid starts at a quarter of an hour.
    static let step: Double = 15
    private static let historyLimit = 30
    static let notOrganizer = "Only the organizer can change this event."
    static let noCalendar = "There is no calendar to add events to."

    init(calendar: CalendarModel) { self.calendar = calendar }

    // MARK: - What can be edited

    func canEdit(_ occurrence: EventOccurrence) -> Bool { calendar.calendar(occurrence.calendar)?.canEdit == true }

    var canCreate: Bool { calendar.calendars.contains(where: \.canEdit) }

    /// Calendars that take new events, under the addresses of their accounts.
    var editableGroups: [(account: AccountID, email: String, calendars: [CalendarInfo])] {
        calendar.calendarGroups.compactMap { group in
            let editable = group.calendars.filter(\.canEdit)
            return editable.isEmpty ? nil : (group.account, group.email, editable)
        }
    }

    /// Where a new event goes unless the user says otherwise.
    var defaultCalendar: CalendarInfo? { defaultCalendar(for: accountOnScreen()) }

    /// The same for an event about something in this account.
    func defaultCalendar(for account: AccountID?) -> CalendarInfo? { calendar.calendars.forNewEvents(calendar.preferences, account: account) }

    /// How long a new event lasts unless the user has drawn it.
    var defaultLength: TimeInterval { TimeInterval(calendar.preferences.eventDuration * 60) }

    // MARK: - The editor

    /// "New Event": at the next full hour if today is on the screen, otherwise in the morning of the first day shown.
    func newEvent() {
        let system = calendar.calendar, now = Date()
        let start: Date
        if calendar.window.contains(now) {
            start = system.nextDate(after: now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? now
        } else {
            let day = calendar.mode == .month ? calendar.anchor : calendar.window.start
            start = calendar.preferences.workingHours.interval(on: day, in: system)?.start ?? day
        }
        newEvent(from: start, to: start.addingTimeInterval(defaultLength))
    }

    /// An event of the usual length at this place of the grid.
    func newEvent(on day: Date, minute: Double) {
        let start = date(on: day, minute: min(Self.floor(minute), 24 * 60 - Self.step))
        newEvent(from: start, to: start.addingTimeInterval(defaultLength))
    }

    /// Opens the editor filled in with a draft and brings its time into view. Nothing is saved until the user says so.
    /// - Parameter account: whose calendar to prefer; nil means the account on the screen.
    /// - Returns: false if another event is being edited, or there is no calendar to add events to.
    @discardableResult
    func newEvent(_ draft: EventDraft, for account: AccountID? = nil) -> Bool {
        guard form == nil else { return false }
        guard let target = defaultCalendar(for: account ?? accountOnScreen()) else {
            show(notice: Self.noCalendar)
            return false
        }
        calendar.reveal(draft.time.interval(in: calendar.zone).start)
        form = EventForm(draft, in: target.id, system: calendar.calendar, preferences: calendar.preferences)
        return true
    }

    func newAllDayEvent(on day: Date) {
        newEvent(from: day, to: calendar.calendar.date(byAdding: .day, value: 1, to: day) ?? day, isAllDay: true)
    }

    private func newEvent(from start: Date, to end: Date, isAllDay: Bool = false) {
        guard form == nil else { return }
        guard let target = defaultCalendar else { return show(notice: Self.noCalendar) }
        calendar.selection = nil
        form = EventForm(start: start, end: end, isAllDay: isAllDay, in: target.id, system: calendar.calendar, preferences: calendar.preferences)
    }

    func edit(_ occurrence: EventOccurrence) async {
        guard form == nil else { return }
        guard canEdit(occurrence) else { return show(notice: Self.text(CalendarEditError.readOnlyCalendar)) }
        // The card stays: it shows everything about the event, and takes the answer.
        if calendar.role(of: occurrence)?.isOrganizedHere == false { return show(notice: Self.notOrganizer) }
        calendar.selection = nil
        guard let details = try? await calendar.store.eventDetails(occurrence.event).fetch() else {
            return show(notice: Self.text(CalendarEditError.eventNotFound))
        }
        guard form == nil else { return }
        // Whatever is changed here, the server would take back.
        guard details.isOrganizedHere else { return show(notice: Self.notOrganizer) }
        form = EventForm(occurrence, details: details, system: calendar.calendar, preferences: calendar.preferences)
    }

    func cancelForm() {
        guard form?.isSaving != true else { return }
        form = nil
    }

    /// Saves what is in the editor and closes it. The editor stays open if the user cancels a question, or if the
    /// event cannot be saved.
    func save() async {
        guard let form, !form.isSaving else { return }
        form.isSaving = true
        form.problem = nil
        defer { form.isSaving = false }
        do {
            try form.validate()
            let owner = calendar.calendar(form.occurrence?.calendar ?? form.calendar)?.accountEmail ?? ""
            if let occurrence = form.occurrence {
                guard try await saveChanges(of: form, to: occurrence, owner: owner) else { return }
            } else {
                var notify = GuestNotification.none
                if form.hasGuests(owner: owner) {
                    guard let answer = await askAboutGuests() else { return }
                    notify = answer
                }
                let draft = form.draft
                let target = form.calendar
                try await perform(in: target, "Event created") { try await $0.create(draft, in: target, notify: notify) }
            }
            // Otherwise the event would be nowhere to be seen.
            if form.isNew || form.changesCalendar, let target = calendar.calendar(form.calendar), !target.isVisible { calendar.setVisible(target, true) }
            self.form = nil
            let start = form.time.interval(in: calendar.zone).start
            if start < calendar.window.start || start >= calendar.window.end { calendar.show(start) }
        } catch {
            form.problem = Self.text(error)
        }
    }

    /// Creates an event without the editor. It cannot have guests: nobody has been asked about writing to them.
    /// - Returns: false if it could not be done; a notice says why.
    func create(_ draft: EventDraft) async -> Bool {
        guard let target = defaultCalendar else {
            show(notice: Self.noCalendar)
            return false
        }
        do {
            try await perform(in: target.id, "Event created") { try await $0.create(draft, in: target.id, notify: .none) }
        } catch {
            show(notice: Self.text(error))
            return false
        }
        if !target.isVisible { calendar.setVisible(target, true) }
        calendar.bringIntoView(draft.time)
        return true
    }

    /// The changed fields first, then the move to another calendar: one action, taken back as one.
    /// - Returns: false if the user cancelled a question.
    private func saveChanges(of form: EventForm, to occurrence: EventOccurrence, owner: String) async throws -> Bool {
        let patch = form.patch, target = form.calendar, isTransfer = form.changesCalendar
        guard patch != EventPatch() || isTransfer else { return true }
        let isMove = patch == EventPatch(time: patch.time)
        // The guests do not see the owner's reminders, so there is nothing to write to them about.
        let isPrivate = !isTransfer && patch == EventPatch(reminders: patch.reminders)
        // A series goes to another calendar as a whole, so there is nothing to ask about that.
        let scopes = patch == EventPatch() ? [.this] : form.scopes
        guard let answer = await questions(isTransfer ? .updateAndTransfer : isMove ? .move : .update, occurrence, scopes: scopes,
                                           hasGuests: !isPrivate && form.hasGuests(owner: owner)) else { return false }
        let (source, engine) = try engine(of: occurrence.calendar)
        var edits: [(account: AccountID, undo: CalendarUndo)] = []
        if patch != EventPatch() {
            edits.append((source, try await engine.update(occurrence, patch, scope: answer.scope, notify: answer.notify)))
        }
        if isTransfer {
            // "This and following" has made a series of its own, and that is the one to move.
            var moved = occurrence
            if let event = edits.first?.undo.event { moved.event = event }
            // Within an account the guests have already had a letter about the changes.
            let isSameAccount = calendar.calendar(target)?.account == source
            do {
                edits.append((source, try await engine.move(moved, to: target, notify: edits.isEmpty || !isSameAccount ? answer.notify : .none)))
            } catch {
                // All or nothing: the editor stays open with everything still to save.
                for edit in edits { try? await engine.undo(edit.undo) }
                throw error
            }
        }
        remember(edits, patch == EventPatch() || (isMove && !isTransfer) ? "Event moved" : isTransfer ? "Event updated and moved" : "Event updated")
        return true
    }

    // MARK: - Answering

    /// Answers an invitation.
    /// - Parameter wholeSeries: nil asks about an event that repeats.
    func respond(to occurrence: EventOccurrence, _ response: AttendeeResponse, wholeSeries: Bool? = nil) async {
        do {
            guard canEdit(occurrence) else { throw CalendarEditError.readOnlyCalendar }
            var isWhole = wholeSeries ?? false
            if wholeSeries == nil, occurrence.isRecurring, try await details(of: occurrence).series != nil {
                calendar.selection = nil
                let scopes: [RecurrenceScope] = [.this, .all]
                guard let index = await ask(.scope(.respond, title: EventText.title(occurrence), scopes)) else { return }
                isWhole = scopes[index] == .all
            }
            // The same answer again is no answer. In a series the others may differ.
            guard isWhole || occurrence.myResponse != response else { return }
            let text = switch response {
            case .accepted: "Invitation accepted"
            case .tentative: "Answered maybe"
            case .declined: "Invitation declined"
            case .needsAction: "Answer removed"
            }
            try await perform(in: occurrence.calendar, text) { try await $0.respond(to: occurrence, response, wholeSeries: isWhole) }
        } catch {
            show(notice: Self.text(error))
        }
    }

    // MARK: - Reminders

    /// Changes when the owner is reminded, in someone else's event too: nobody but the owner sees it.
    func setReminders(of occurrence: EventOccurrence, _ reminders: EventReminders) async {
        do {
            guard canEdit(occurrence) else { throw CalendarEditError.readOnlyCalendar }
            let details = try await details(of: occurrence)
            let scopes = Self.scopes(details)
            // The card would lie over the question.
            if occurrence.isRecurring, scopes != [.this] { calendar.selection = nil }
            guard let answer = await questions(.update, occurrence, scopes: scopes, hasGuests: false) else { return }
            try await perform(in: occurrence.calendar, "Reminder changed") {
                try await $0.update(occurrence, EventPatch(reminders: reminders), scope: answer.scope)
            }
        } catch {
            show(notice: Self.text(error))
        }
    }

    // MARK: - Deleting

    func delete(_ occurrence: EventOccurrence) async {
        calendar.selection = nil
        do {
            guard canEdit(occurrence) else { throw CalendarEditError.readOnlyCalendar }
            let details = try await details(of: occurrence)
            guard let answer = await questions(.delete, occurrence, scopes: Self.scopes(details), hasGuests: Self.hasGuests(details),
                                               isInvitation: !details.isOrganizedHere) else { return }
            try await perform(in: occurrence.calendar, "Event deleted") {
                try await $0.delete(occurrence, scope: answer.scope, notify: answer.notify)
            }
        } catch {
            show(notice: Self.text(error))
        }
    }

    // MARK: - Dragging

    /// Draws a new event between two places of a day, in minutes from midnight.
    func draw(on day: Date, from: Double, to: Double) {
        guard !isIgnoringDrag, canCreate, form == nil, drag?.isDropped != true else { return }
        let first = max(0, Self.floor(min(from, to)))
        let last = min(24 * 60, max(first + Self.step, (max(from, to) / Self.step).rounded(.up) * Self.step))
        set(Drag(kind: .draw, time: .timed(start: date(on: day, minute: first), end: date(on: day, minute: last), timeZone: calendar.zone.identifier)))
    }

    /// Moves an event by whole days, and by minutes if it has hours.
    func move(_ occurrence: EventOccurrence, days: Int, minutes: Double = 0) {
        guard canDrag(occurrence) else { return }
        let system = calendar.calendar
        switch occurrence.time {
        case let .allDay(start, end):
            set(Drag(kind: .move, occurrence: occurrence, time: .allDay(start: start.adding(days: days), end: end.adding(days: days))))
        case let .timed(start, end, zone):
            var moved = system.date(byAdding: .day, value: days, to: start) ?? start
            if minutes != 0 {
                // Snapped to the grid, not by the grid's step: an event at 9:07 lands on a quarter.
                let minute = Self.minute(of: start, system)
                let target = min(max(0, Self.round(minute + minutes)), 24 * 60 - Self.step)
                // Back where it started is no change at all.
                if abs(minutes) >= Self.step / 2 { moved = date(on: system.startOfDay(for: moved), minute: target) }
            }
            set(Drag(kind: .move, occurrence: occurrence,
                     time: .timed(start: moved, end: moved.addingTimeInterval(end.timeIntervalSince(start)), timeZone: zone)))
        }
    }

    /// An all-day event goes to the hours and lasts one of them.
    func moveToHours(_ occurrence: EventOccurrence, on day: Date, minute: Double) {
        guard canDrag(occurrence) else { return }
        let start = date(on: day, minute: min(max(0, Self.floor(minute)), 24 * 60 - Self.step))
        set(Drag(kind: .move, occurrence: occurrence, time: .timed(start: start, end: start.addingTimeInterval(3600), timeZone: calendar.zone.identifier)))
    }

    /// An event with hours takes the whole day instead.
    func moveToAllDay(_ occurrence: EventOccurrence, on day: Date) {
        guard canDrag(occurrence) else { return }
        let day = CalendarDay(day, in: calendar.zone)
        set(Drag(kind: .move, occurrence: occurrence, time: .allDay(start: day, end: day.adding(days: 1))))
    }

    /// Moves the end of an event.
    /// - Parameter day: the day whose column the end is in: an event that ends at midnight ends there, not on the next.
    func resize(_ occurrence: EventOccurrence, on day: Date, minutes: Double) {
        guard canDrag(occurrence), case let .timed(start, end, zone) = occurrence.time else { return }
        let system = calendar.calendar
        let next = system.date(byAdding: .day, value: 1, to: day) ?? day
        let minute = end >= next ? 24 * 60 : Self.minute(of: end, system)
        var moved = end
        if abs(minutes) >= Self.step / 2 { moved = date(on: day, minute: min(24 * 60, max(0, Self.round(minute + minutes)))) }
        moved = max(moved, start.addingTimeInterval(Self.step * 60))
        // Shorter than a step already and not moved: leave it.
        if abs(minutes) < Self.step / 2 { moved = end }
        set(Drag(kind: .resize, occurrence: occurrence, time: .timed(start: start, end: moved, timeZone: zone)))
    }

    /// The mouse is released.
    func drop() async {
        if isIgnoringDrag { return isIgnoringDrag = false }
        guard let drag, !drag.isDropped else { return }
        guard let occurrence = drag.occurrence else {
            self.drag = nil
            let span = drag.time.interval(in: calendar.zone)
            return newEvent(from: span.start, to: span.end)
        }
        guard drag.time != occurrence.time else { return self.drag = nil }
        self.drag?.isDropped = true
        do {
            let details = try await details(of: occurrence)
            guard let answer = await questions(.move, occurrence, scopes: Self.scopes(details), hasGuests: Self.hasGuests(details)) else {
                return self.drag = nil
            }
            try await perform(in: occurrence.calendar, drag.kind == .resize ? "Event resized" : "Event moved") {
                try await $0.update(occurrence, EventPatch(time: drag.time), scope: answer.scope, notify: answer.notify)
            }
            // The event is on its new place as soon as the grid reads it; until then the preview stands in for it.
            try? await Task.sleep(for: .milliseconds(400))
            if self.drag?.isDropped == true { self.drag = nil }
        } catch {
            self.drag = nil
            show(notice: Self.text(error))
        }
    }

    /// Esc: the event stays where it was.
    /// - Returns: false if nothing was being dragged.
    func cancelDrag() -> Bool {
        guard let drag, !drag.isDropped else { return false }
        self.drag = nil
        isIgnoringDrag = true
        return true
    }

    var isDragging: Bool { drag.map { !$0.isDropped } ?? false }

    /// The grid has new events.
    func occurrencesChanged(_ occurrences: [EventOccurrence]) {
        guard let drag, let dragged = drag.occurrence else { return }
        let current = occurrences.first { $0.id == dragged.id }
        // Moved by the drop, or gone while it was being dragged.
        if current == nil || (drag.isDropped && current != dragged) { resetDrag() }
    }

    /// The view under the mouse is gone, and with it the report that the mouse was released.
    func resetDrag() {
        mouse.stop()
        drag = nil
        isIgnoringDrag = false
    }

    /// The event in its new place, or the one being created.
    var preview: Preview? {
        if let drag {
            let span = drag.time.interval(in: calendar.zone)
            return Preview(title: drag.occurrence.map(EventText.title) ?? "New event", calendar: drag.occurrence?.calendar ?? defaultCalendar?.id,
                           start: span.start, end: span.end, isAllDay: drag.time.isAllDay)
        }
        if let form, form.isNew {
            let span = form.time.interval(in: calendar.zone)
            return Preview(title: form.title.isEmpty ? "New event" : form.title, calendar: form.calendar, start: span.start, end: span.end,
                           isAllDay: form.isAllDay)
        }
        return form == nil ? calendar.quickAdd.preview : nil
    }

    private func canDrag(_ occurrence: EventOccurrence) -> Bool {
        guard !isIgnoringDrag, form == nil, drag?.isDropped != true, canEdit(occurrence) else { return false }
        if drag?.occurrence?.id == occurrence.id || calendar.role(of: occurrence)?.isOrganizedHere != false { return true }
        // Said once, not on every step of the mouse.
        isIgnoringDrag = true
        show(notice: Self.notOrganizer)
        return false
    }

    private func set(_ new: Drag) {
        // The mouse reports every pixel; the grid is redrawn only when the event has moved by a step.
        guard drag != new else { return }
        if calendar.selection != nil { calendar.selection = nil }
        drag = new
    }

    /// By the clock, so that a day with a clock change still puts 10:00 at 10:00.
    private func date(on day: Date, minute: Double) -> Date {
        let minute = Int(minute), system = calendar.calendar
        if minute >= 24 * 60 { return system.date(byAdding: .day, value: 1, to: day) ?? day }
        return system.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day) ?? day
    }

    private static func minute(of date: Date, _ system: Calendar) -> Double {
        let parts = system.dateComponents([.hour, .minute], from: date)
        return Double((parts.hour ?? 0) * 60 + (parts.minute ?? 0))
    }

    private static func floor(_ minute: Double) -> Double { (minute / step).rounded(.down) * step }
    private static func round(_ minute: Double) -> Double { (minute / step).rounded() * step }

    // MARK: - Questions

    private func details(of occurrence: EventOccurrence) async throws -> EventDetails {
        guard let details = try await calendar.store.eventDetails(occurrence.event).fetch() else { throw CalendarEditError.eventNotFound }
        return details
    }

    private static func hasGuests(_ details: EventDetails) -> Bool {
        EventForm.guests(of: details).contains { $0.email.lowercased() != details.calendar.accountEmail.lowercased() }
    }

    /// Someone may have invited the owner to one occurrence of their series: the rest of it is not in the calendar.
    /// The series of someone else cannot be cut in two.
    private static func scopes(_ details: EventDetails) -> [RecurrenceScope] {
        details.series == nil ? [.this] : details.isOrganizedHere ? RecurrenceScope.allCases : [.this, .all]
    }

    /// Which events of a series the change is about, and whether to write to the guests. nil: the user changed their mind.
    private func questions(_ change: Change, _ occurrence: EventOccurrence, scopes: [RecurrenceScope], hasGuests: Bool,
                           isInvitation: Bool = false) async -> (scope: RecurrenceScope, notify: GuestNotification)? {
        var scope = RecurrenceScope.this
        if occurrence.isRecurring, scopes != [.this] {
            guard let index = await ask(.scope(change, title: EventText.title(occurrence), scopes)) else { return nil }
            scope = scopes[index]
        }
        guard hasGuests else { return (scope, .none) }
        guard let answer = await ask(isInvitation ? .organizer : .guests) else { return nil }
        return (scope, answer == 0 ? .all : .none)
    }

    private func askAboutGuests() async -> GuestNotification? {
        await ask(.guests).map { $0 == 0 ? .all : .none }
    }

    // MARK: - Doing and undoing

    private func engine(of id: CalendarID) throws -> (account: AccountID, engine: CalendarEngine) {
        guard let account = calendar.calendar(id)?.account, let engine = calendar.engine(of: account) else { throw CalendarEditError.eventNotFound }
        return (account, engine)
    }

    private func perform(in id: CalendarID, _ text: String, _ edit: (CalendarEngine) async throws -> CalendarUndo) async throws {
        let (account, engine) = try engine(of: id)
        remember([(account, try await edit(engine))], text)
    }

    private func remember(_ edits: [(account: AccountID, undo: CalendarUndo)], _ text: String) {
        // The server may have refused an edit before we got here.
        let refused = calendar.refusedEdits
        let action = Action(edits: edits.filter { !refused.contains($0.undo.id) })
        guard !action.edits.isEmpty else { return }
        history.append(action)
        if history.count > Self.historyLimit { history.removeFirst() }
        show(Toast(text: text, action: action.id))
    }

    var canUndo: Bool { !history.isEmpty }

    /// Takes back the last action; again, the one before it.
    func undo() async {
        guard let last = history.popLast() else { return }
        show(nil)
        do {
            for edit in last.edits.reversed() {
                guard let engine = calendar.engine(of: edit.account) else { return }
                try await engine.undo(edit.undo)
            }
            show(Toast(text: "Change undone"))
        } catch {
            show(notice: Self.text(error))
        }
    }

    /// The account is gone, and its edits can no longer be taken back.
    func forgetEdits(of account: AccountID) {
        history.removeAll { $0.edits.contains { $0.account == account } }
        hideStaleToast()
    }

    /// The server has refused these edits, so there is nothing to take back. The others are still there.
    func forgetEdits(_ refused: Set<UUID>) {
        for index in history.indices { history[index].edits.removeAll { refused.contains($0.undo.id) } }
        history.removeAll(where: \.edits.isEmpty)
        hideStaleToast()
    }

    /// The button of a toast takes back the last action, which must be the one the toast is about.
    private func hideStaleToast() {
        if let action = toast?.action, history.last?.id != action { show(nil) }
    }

    private func show(_ toast: Toast?) {
        self.toast = toast
        toastTask?.cancel()
        guard let toast else { return }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(toast.canUndo ? 8 : 3))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    private static func text(_ error: any Error) -> String {
        if case CalendarEditError.seriesDayIsFixed = error {
            return "This series repeats on a fixed day, so it can’t move to another day as a whole. Move only this event, or change how it repeats."
        }
        return ErrorText.describe(error)
    }
}

/// What has to be asked before a change is made.
enum Question {
    case scope(CalendarEditor.Change, title: String, [RecurrenceScope])
    /// The buttons: write to the guests, don't.
    case guests
    /// The same about someone else's event that leaves the calendar.
    case organizer

    private var text: (title: String, message: String, buttons: [String]) {
        switch self {
        case let .scope(change, title, scopes):
            let verb = switch change {
            case .update, .updateAndTransfer: "Change"
            case .move: "Move"
            case .delete: "Delete"
            case .respond: "Answer"
            }
            var message = "“\(title)” is part of a series."
            if case .updateAndTransfer = change {
                message += " The series moves to the other calendar; with “This and Following Events”, the earlier ones stay where they are."
            }
            if case .respond = change { message += " “All Events” keeps the answers you gave to single events." }
            return ("\(verb) a repeating event?", message, scopes.map {
                switch $0 {
                case .this: "This Event"
                case .following: "This and Following Events"
                case .all: "All Events"
                }
            })
        case .guests:
            return ("Send updates to guests?", "They can get an email about this change.", ["Send", "Don’t Send"])
        case .organizer:
            return ("Tell the organizer?", "They can get an email that you are not coming.", ["Send", "Don’t Send"])
        }
    }

    /// A question over the calendar, or over the editor if it is open. The index of the button; nil: cancelled.
    @MainActor
    func ask() async -> Int? {
        let text = text, alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.message
        for button in text.buttons { alert.addButton(withTitle: button) }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.isMailWindow }) else { return nil }
        let response = await alert.beginSheetModal(for: window.attachedSheet ?? window)
        // The next question must not wait for this one to slide away.
        alert.window.orderOut(nil)
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return text.buttons.indices.contains(index) ? index : nil
    }
}
