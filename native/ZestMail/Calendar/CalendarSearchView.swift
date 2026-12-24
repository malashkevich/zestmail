import SwiftUI
import ZestStore

/// The search field of the calendar header. ↑ and ↓ go through the results, Return opens one, Esc returns to the grid.
struct CalendarSearchField: View {
    @Bindable var search: CalendarSearchModel

    @FocusState private var isFocused: Bool
    /// The request that has been met.
    @State private var met = 0

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.Palette.textTertiary)
            TextField("Search Events", text: $search.query, prompt: Text("Search events").foregroundStyle(Theme.Palette.textTertiary))
                .textFieldStyle(.plain)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .focused($isFocused)
                .onSubmit { search.openSelected() }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.escape) {
                    search.close()
                    isFocused = false
                    return .handled
                }
            if !search.query.isEmpty {
                Button {
                    search.close()
                    isFocused = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(ActionHint.text("Clear Search", key: "Esc"))
                .accessibilityLabel("Clear Search")
            } else if !isFocused {
                Text("⌘F").font(Theme.Font.caption).foregroundStyle(Theme.Palette.textTertiary).accessibilityHidden(true)
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 7)
        .fieldChrome(isFocused: isFocused)
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
        .onChange(of: search.focusRequest, initial: true) { focusIfNeeded() }
        // Left empty, the field of a narrow header folds back into its button.
        .onChange(of: isFocused) { if !isFocused, search.query.isEmpty { search.close() } }
        // An opened result takes the keys to the grid.
        .onChange(of: search.isActive) { if !search.isActive, !search.isExpanded { isFocused = false } }
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        guard search.isActive else { return .ignored }
        search.moveSelection(offset)
        return .handled
    }

    private func focusIfNeeded() {
        guard search.isExpanded, met != search.focusRequest else { return }
        met = search.focusRequest
        // A field that has just appeared cannot take the focus yet.
        Task { isFocused = true }
    }
}

/// What was found, in place of the grid.
struct CalendarSearchResults: View {
    let calendar: CalendarModel
    let search: CalendarSearchModel

    var body: some View {
        Group {
            if !search.results.isEmpty {
                list
            } else if search.isSearching {
                Color.clear
            } else {
                StateMessage(systemImage: "magnifyingglass", title: "No events found",
                             message: "Only the calendars checked in the sidebar are searched.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Palette.card)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
                    section("Upcoming", search.upcoming)
                    section("Past", search.past)
                    if search.results.count >= CalendarSearchModel.limit {
                        Text("These are the nearest \(CalendarSearchModel.limit) events. Type more to find others.")
                            .font(Theme.Font.small)
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .padding(Theme.Space.l)
                    }
                }
                .padding(.bottom, Theme.Space.s)
            }
            .onChange(of: search.selectedID) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ events: [EventOccurrence]) -> some View {
        if !events.isEmpty {
            Section {
                ForEach(events) { event in
                    CalendarSearchRow(calendar: calendar, occurrence: event, terms: search.terms, isSelected: event.id == search.selectedID) {
                        search.open(event)
                    }
                    .id(event.id)
                }
            } header: {
                Text(title)
                    .font(Theme.Font.sectionTitle)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.l)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .background(Theme.Palette.sectionBar)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }
}

private struct CalendarSearchRow: View {
    let calendar: CalendarModel
    let occurrence: EventOccurrence
    let terms: [String]
    let isSelected: Bool
    let open: () -> Void

    @State private var isHovered = false

    var body: some View {
        let look = calendar.look(of: occurrence)
        Button(action: open) {
            HStack(spacing: Theme.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(day).font(Theme.Font.smallMedium).foregroundStyle(Theme.Palette.textPrimary)
                    Text(hours).font(Theme.Font.caption).foregroundStyle(Theme.Palette.textSecondary)
                }
                .monospacedDigit()
                .frame(width: 128, alignment: .leading)
                RoundedRectangle(cornerRadius: 1.5).fill(look.color).frame(width: 3, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(marked(EventText.title(occurrence)))
                            .font(Theme.Font.bodyMedium)
                            .strikethrough(look.isDeclined)
                            .foregroundStyle(Theme.Palette.textPrimary)
                        if occurrence.isRecurring {
                            Image(systemName: "repeat")
                                .font(Theme.Font.smallIcon)
                                .foregroundStyle(isSelected ? Theme.Palette.textSecondary : Theme.Palette.textTertiary)
                                .help("Repeats")
                                .accessibilityLabel("Repeats")
                        }
                    }
                    if let location = occurrence.location {
                        Text(marked(location)).font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            .padding(.horizontal, Theme.Space.s)
            .frame(height: 46)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                .fill(isSelected ? Theme.Palette.accentSoft : isHovered ? Theme.Palette.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Space.s)
        .padding(.top, 2)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var day: String { text(occurrence.start) }

    private func text(_ date: Date) -> String {
        let style = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated)
        return date.formatted(calendar.calendar.isDate(date, equalTo: Date(), toGranularity: .year) ? style : style.year())
    }

    private var hours: String {
        guard occurrence.isAllDay else { return EventText.span(occurrence) }
        let last = calendar.calendar.date(byAdding: .day, value: -1, to: occurrence.end) ?? occurrence.start
        return last > occurrence.start ? "until \(text(last))" : "All day"
    }

    /// The found words, compared the way the search itself does it: a word can be a part of a longer one.
    private func marked(_ string: String) -> AttributedString {
        var result = AttributedString(string)
        for term in terms {
            var rest = string.startIndex..<string.endIndex
            while let hit = string.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: rest), !hit.isEmpty {
                if let range = Range(hit, in: result) {
                    result[range].swiftUI.foregroundColor = Theme.Palette.accentText
                    result[range].swiftUI.backgroundColor = isSelected ? Theme.Palette.accentEdge : Theme.Palette.accentSoft
                }
                rest = hit.upperBound..<string.endIndex
            }
        }
        return result
    }
}
