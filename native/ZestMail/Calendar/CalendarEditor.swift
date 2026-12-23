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
        var canUndo: Bool
    }

    enum Change { case update, move, delete }

    /// The open editor.
    var form: EventForm?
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
    /// The latest edits, for ⌘Z.
    @ObservationIgnored private var history: [(account: AccountID, undo: CalendarUndo)] = []
    /// Esc was pressed, but the mouse is still down.
    @ObservationIgnored private var isIgnoringDrag = false
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// Everything on the grid starts at a quarter of an hour.
    static let step: Double = 15
    private static let historyLimit = 30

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
    var defaultCalendar: CalendarInfo? {
        let editable = calendar.calendars.filter(\.canEdit)
        let own = accountOnScreen().map { account in editable.filter { $0.account == account } } ?? []
        return own.first(where: \.isPrimary) ?? own.first ?? editable.first(where: \.isPrimary) ?? editable.first
    }

    // MARK: - The editor

    /// "New Event": at the next full hour if today is on the screen, otherwise in the morning of the first day shown.
    func newEvent() {
        let system = calendar.calendar, now = Date()
        let start: Date
        if calendar.window.contains(now) {
            start = system.nextDate(after: now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? now
        } else {
            let day = calendar.mode == .month ? calendar.anchor : calendar.window.start
            start = system.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        }
        newEvent(from: start, to: start.addingTimeInterval(3600))
    }

    /// An hour at this place of the grid.
    func newEvent(on day: Date, minute: Double) {
        let start = date(on: day, minute: min(Self.floor(minute), 24 * 60 - Self.step))
        newEvent(from: start, to: start.addingTimeInterval(3600))
    }

    func newAllDayEvent(on day: Date) {
        newEvent(from: day, to: calendar.calendar.date(byAdding: .day, value: 1, to: day) ?? day, isAllDay: true)
    }

    private func newEvent(from start: Date, to end: Date, isAllDay: Bool = false) {
        guard form == nil else { return }
        guard let target = defaultCalendar else { return show(notice: "There is no calendar to add events to.") }
        calendar.selection = nil
        form = EventForm(start: start, end: end, isAllDay: isAllDay, in: target.id, system: calendar.calendar)
    }

    func edit(_ occurrence: EventOccurrence) async {
        guard form == nil else { return }
        guard canEdit(occurrence) else { return show(notice: Self.text(CalendarEditError.readOnlyCalendar)) }
        calendar.selection = nil
        guard let details = try? await calendar.store.eventDetails(occurrence.event).fetch() else {
            return show(notice: Self.text(CalendarEditError.eventNotFound))
        }
        guard form == nil else { return }
        form = EventForm(occurrence, details: details, system: calendar.calendar)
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
            let owner = calendar.calendar(form.calendar)?.accountEmail ?? ""
            if let occurrence = form.occurrence {
                let patch = form.patch
                guard patch != EventPatch() else { return self.form = nil }
                let isMove = patch == EventPatch(time: patch.time)
                guard let answer = await questions(isMove ? .move : .update, occurrence, scopes: form.scopes,
                                                   hasGuests: form.hasGuests(owner: owner)) else { return }
                try await perform(in: occurrence.calendar, isMove ? "Event moved" : "Event updated") {
                    try await $0.update(occurrence, patch, scope: answer.scope, notify: answer.notify)
                }
            } else {
                var notify = GuestNotification.none
                if form.hasGuests(owner: owner) {
                    guard let answer = await askAboutGuests() else { return }
                    notify = answer
                }
                let draft = form.draft
                try await perform(in: form.calendar, "Event created") { try await $0.create(draft, in: form.calendar, notify: notify) }
                // Otherwise the new event would be nowhere to be seen.
                if let target = calendar.calendar(form.calendar), !target.isVisible { calendar.setVisible(target, true) }
            }
            self.form = nil
            let start = form.time.interval(in: calendar.zone).start
            if start < calendar.window.start || start >= calendar.window.end { calendar.show(start) }
        } catch {
            form.problem = Self.text(error)
        }
    }

    // MARK: - Deleting

    func delete(_ occurrence: EventOccurrence) async {
        calendar.selection = nil
        do {
            guard canEdit(occurrence) else { throw CalendarEditError.readOnlyCalendar }
            guard let answer = await questions(.delete, occurrence, hasGuests: try await hasGuests(occurrence)) else { return }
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
            guard let answer = await questions(.move, occurrence, hasGuests: try await hasGuests(occurrence)) else { return self.drag = nil }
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
        return nil
    }

    private func canDrag(_ occurrence: EventOccurrence) -> Bool {
        !isIgnoringDrag && form == nil && drag?.isDropped != true && canEdit(occurrence)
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

    private func hasGuests(_ occurrence: EventOccurrence) async throws -> Bool {
        guard let details = try await calendar.store.eventDetails(occurrence.event).fetch() else { throw CalendarEditError.eventNotFound }
        return EventForm.guests(of: details).contains { $0.email.lowercased() != details.calendar.accountEmail.lowercased() }
    }

    /// Which events of a series the change is about, and whether to write to the guests. nil: the user changed their mind.
    private func questions(_ change: Change, _ occurrence: EventOccurrence, scopes: [RecurrenceScope] = RecurrenceScope.allCases,
                           hasGuests: Bool) async -> (scope: RecurrenceScope, notify: GuestNotification)? {
        var scope = RecurrenceScope.this
        if occurrence.isRecurring {
            guard let index = await ask(.scope(change, title: EventText.title(occurrence), scopes)) else { return nil }
            scope = scopes[index]
        }
        guard hasGuests else { return (scope, .none) }
        guard let notify = await askAboutGuests() else { return nil }
        return (scope, notify)
    }

    private func askAboutGuests() async -> GuestNotification? {
        await ask(.guests).map { $0 == 0 ? .all : .none }
    }

    // MARK: - Doing and undoing

    private func perform(in id: CalendarID, _ text: String, _ edit: (CalendarEngine) async throws -> CalendarUndo) async throws {
        guard let account = calendar.calendar(id)?.account, let engine = calendar.engine(of: account) else { throw CalendarEditError.eventNotFound }
        let undo = try await edit(engine)
        history.append((account, undo))
        if history.count > Self.historyLimit { history.removeFirst() }
        show(Toast(text: text, canUndo: true))
    }

    var canUndo: Bool { !history.isEmpty }

    /// Takes back the last edit; again, the one before it.
    func undo() async {
        guard let last = history.popLast() else { return }
        show(nil)
        guard let engine = calendar.engine(of: last.account) else { return }
        do {
            try await engine.undo(last.undo)
            show(Toast(text: "Change undone", canUndo: false))
        } catch {
            show(notice: Self.text(error))
        }
    }

    /// The account's edits can no longer be taken back: it is gone, or the server has refused one of them.
    func forgetEdits(of account: AccountID) {
        guard history.contains(where: { $0.account == account }) else { return }
        history.removeAll { $0.account == account }
        show(nil)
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

    private func show(notice text: String) {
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

    private var text: (title: String, message: String, buttons: [String]) {
        switch self {
        case let .scope(change, title, scopes):
            let verb = switch change {
            case .update: "Change"
            case .move: "Move"
            case .delete: "Delete"
            }
            return ("\(verb) a repeating event?", "“\(title)” is part of a series.", scopes.map {
                switch $0 {
                case .this: "This Event"
                case .following: "This and Following Events"
                case .all: "All Events"
                }
            })
        case .guests:
            return ("Send updates to guests?", "They can get an email about this change.", ["Send", "Don’t Send"])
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
