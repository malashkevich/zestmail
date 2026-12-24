import Foundation
import Observation
import ZestStore

/// Finding events by text in the visible calendars of all accounts. The results lie over the grid, which stays where
/// it was.
@Observable @MainActor
final class CalendarSearchModel {
    var query = "" {
        didSet { if query != oldValue { queryChanged(from: oldValue) } }
    }
    /// Found events that are not over, the nearest first.
    private(set) var upcoming: [EventOccurrence] = []
    /// The most recent first.
    private(set) var past: [EventOccurrence] = []
    private(set) var selectedID: EventOccurrence.ID?
    /// The results are not of the present text yet.
    private(set) var isSearching = false
    /// The words of the text the results are for.
    private(set) var terms: [String] = []

    /// A narrow header has a button in place of the field until the search is wanted.
    private(set) var isExpanded = false
    /// Changes whenever the cursor should go to the field.
    private(set) var focusRequest = 0

    @ObservationIgnored private unowned let calendar: CalendarModel
    @ObservationIgnored private var task: Task<Void, Never>?

    static let limit = 100
    /// Every search reads all events, so it waits for a pause in typing.
    private static let typingDelay = Duration.milliseconds(200)

    init(calendar: CalendarModel) { self.calendar = calendar }

    var isActive: Bool { !query.allSatisfy(\.isWhitespace) }
    var results: [EventOccurrence] { upcoming + past }
    var selected: EventOccurrence? { results.first { $0.id == selectedID } }

    /// ⌘F.
    func focus() {
        calendar.quickAdd.close()
        calendar.selection = nil
        isExpanded = true
        focusRequest += 1
    }

    /// Back to the grid.
    func close() {
        if isExpanded { isExpanded = false }
        if !query.isEmpty { query = "" }
    }

    /// Arrow keys: the selection stops at both ends.
    func moveSelection(_ offset: Int) {
        let results = results
        guard !results.isEmpty else { return }
        let index = results.firstIndex { $0.id == selectedID } ?? (offset > 0 ? -1 : results.count)
        selectedID = results[min(max(index + offset, 0), results.count - 1)].id
    }

    /// Shows the event on the grid with its card.
    func open(_ occurrence: EventOccurrence) {
        close()
        Task { await calendar.reveal(occurrence) }
    }

    /// Return. While a search is running the list is still about the old text, and nobody means that.
    func openSelected() {
        if !isSearching, let selected { open(selected) }
    }

    private func queryChanged(from old: String) {
        let words = Self.words(query)
        // An extra space changes nothing.
        guard words != Self.words(old) else { return }
        task?.cancel()
        guard !words.isEmpty else {
            (upcoming, past, selectedID, terms, isSearching) = ([], [], nil, [], false)
            return
        }
        calendar.selection = nil
        isSearching = true
        let now = Date(), found = calendar.store.searchEvents(query, now: now, zone: calendar.zone, limit: Self.limit)
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.typingDelay)
                // Goes on until the text changes: an event may be edited or arrive meanwhile.
                for try await events in found.values {
                    guard let self, !Task.isCancelled else { return }
                    self.show(events, words, now)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.show([], words, now)
            }
        }
    }

    private func show(_ events: [EventOccurrence], _ words: [String], _ now: Date) {
        let isNew = terms != words
        upcoming = events.filter { $0.end > now }
        past = events.filter { $0.end <= now }
        terms = words
        isSearching = false
        // Return opens the best match of a new text; while the text is the same, the choice is the user's.
        if isNew || !events.contains(where: { $0.id == selectedID }) { selectedID = results.first?.id }
    }

    private static func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }
}
