import Foundation
import Observation
import ZestCore
import ZestStore

/// Making an event out of a line of text. While the line is being typed, the grid shows where the event would be.
@Observable @MainActor
final class QuickAddModel {
    private(set) var isOpen = false
    var text = "" {
        didSet { if text != oldValue { parse() } }
    }
    /// What the text means; nil while there is nothing to read.
    private(set) var result: QuickAddResult?
    private(set) var isSaving = false
    /// Changes whenever the cursor should go to the field.
    private(set) var focusRequest = 0

    @ObservationIgnored private unowned let calendar: CalendarModel
    /// The day that was on the screen before the text took the grid elsewhere, and the one it was taken to.
    @ObservationIgnored private var detour: (from: Date, to: Date)?

    private static let untitled = "New event"

    init(calendar: CalendarModel) { self.calendar = calendar }

    var canCreate: Bool { calendar.editor.canCreate }
    /// The calendar the event goes to.
    var target: CalendarInfo? { calendar.editor.defaultCalendar }

    var preview: CalendarEditor.Preview? {
        guard isOpen, let result, let target else { return nil }
        let span = result.time.interval(in: calendar.zone)
        return .init(title: title(of: result), calendar: target.id, start: span.start, end: span.end, isAllDay: result.time.isAllDay)
    }

    func open() {
        calendar.search.close()
        calendar.selection = nil
        isOpen = true
        focusRequest += 1
    }

    /// Esc: the grid goes back to where it was, unless the user has moved on from there.
    func close() {
        guard isOpen else { return }
        isOpen = false
        text = ""
        if let detour, calendar.anchor == detour.to { calendar.show(detour.from) }
        detour = nil
    }

    /// Creates the event as the preview shows it. The field stays open for the next one.
    func submit() async {
        guard !isSaving, let result else { return }
        isSaving = true
        defer { isSaving = false }
        let line = text
        guard await calendar.editor.create(draft(result, title: title(of: result))) else { return }
        // The grid stays with the new event.
        detour = nil
        if text == line { text = "" }
    }

    /// Goes on in the editor.
    func openDetails() {
        if let result {
            // Without a title the editor shows its own placeholder.
            guard calendar.editor.newEvent(draft(result, title: result.title)) else { return }
        } else {
            calendar.editor.newEvent()
        }
        detour = nil
        close()
    }

    private func title(of result: QuickAddResult) -> String { result.title.isEmpty ? Self.untitled : result.title }

    private func draft(_ result: QuickAddResult, title: String) -> EventDraft {
        EventDraft(title: title, location: result.location, time: result.time, recurrence: result.recurrence)
    }

    private func parse() {
        result = QuickAdd.parse(text, now: Date(), calendar: calendar.calendar, defaultDuration: calendar.editor.defaultLength)
        guard isOpen, let result else { return }
        let before = calendar.anchor
        calendar.bringIntoView(result.time)
        if calendar.anchor != before { detour = (detour?.from ?? before, calendar.anchor) }
    }
}
