import SwiftUI
import ZestStore

/// A day or a week by the hour: day titles, the strip of all-day events, then the scrolling grid.
struct TimeGridView: View {
    let calendar: CalendarModel

    private enum Metrics {
        static let hourHeight: CGFloat = 52
        static let gutter: CGFloat = 58
        static let barHeight: CGFloat = 22
        static let barGap: CGFloat = 2
        /// An event shorter than this is drawn this tall, and counts as this long when placing neighbours.
        static let minimumMinutes: Double = 22
        /// How far the mouse travels before a press becomes a drag.
        static let dragDistance: CGFloat = 4
        /// The part of a block at its lower edge that changes its length.
        static let resizeHeight: CGFloat = 7
    }

    /// Places of the mouse while dragging: a block does not know where the other days are.
    private static let gridSpace = "calendar.grid", stripSpace = "calendar.strip"

    var body: some View {
        let days = calendar.days
        VStack(spacing: 0) {
            dayTitles(days)
            allDayStrip(days)
            Hairline()
            ScrollViewReader { proxy in
                ScrollView {
                    HStack(alignment: .top, spacing: 0) {
                        hourLabels
                        ForEach(days, id: \.self) { day in
                            DayColumn(calendar: calendar, day: day)
                        }
                    }
                    .frame(height: Metrics.hourHeight * 24)
                    .coordinateSpace(.named(Self.gridSpace))
                    .background(alignment: .top) { hourLines }
                    .padding(.vertical, Theme.Space.s)
                }
                .onAppear { proxy.scrollTo(firstHour, anchor: .top) }
            }
        }
    }

    /// The hour to open at: a little before now, but never so late that the morning is out of sight.
    private var firstHour: Int { max(0, min(calendar.calendar.component(.hour, from: Date()) - 1, 8)) }

    // MARK: - Titles

    private func dayTitles(_ days: [Date]) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: Metrics.gutter)
            ForEach(days, id: \.self) { day in
                let isToday = calendar.isToday(day)
                Button { calendar.show(day, mode: .day) } label: {
                    HStack(spacing: 6) {
                        Text(day.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                            .font(Theme.Font.caption)
                            .foregroundStyle(isToday ? Theme.Palette.accentText : Theme.Palette.textTertiary)
                        Text(day.formatted(.dateTime.day()))
                            .font(.system(size: 15, weight: .semibold).monospacedDigit())
                            .foregroundStyle(isToday ? Theme.Palette.onZest : Theme.Palette.textPrimary)
                            .frame(minWidth: 26, minHeight: 26)
                            .background(Circle().fill(isToday ? Theme.Palette.zest : .clear))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, Theme.Space.s)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .allowsHitTesting(calendar.mode != .day)
                .accessibilityLabel(day.formatted(.dateTime.weekday(.wide).day().month(.wide)))
            }
        }
        .frame(height: 40)
    }

    // MARK: - All-day events

    private struct Bar: Identifiable {
        var id: String
        /// nil: the event being created.
        var occurrence: EventOccurrence?
        var first: Int
        var last: Int
        var lane: Int
    }

    /// All-day events as bars across the days they cover, packed into as few rows as possible. One that is being
    /// dragged is already on its new days.
    private func bars(_ days: [Date], preview: CalendarEditor.Preview?) -> [Bar] {
        guard let origin = days.first else { return [] }
        let cal = calendar.calendar, dragged = calendar.editor.draggedID
        var lanes: [Int] = []
        var bars: [Bar] = []
        var items: [(id: String, occurrence: EventOccurrence?, start: Date, end: Date)] = calendar.occurrences.filter(\.isAllDay).map {
            if $0.id == dragged, let preview { ($0.id, $0, preview.start, preview.end) } else { ($0.id, $0, $0.start, $0.end) }
        }
        if dragged == nil, let preview, preview.isAllDay { items.append(("new", nil, preview.start, preview.end)) }
        items.sort { ($0.start, $1.end) < ($1.start, $0.end) }
        for item in items {
            let from = cal.dateComponents([.day], from: origin, to: item.start).day ?? 0
            let to = (cal.dateComponents([.day], from: origin, to: item.end.addingTimeInterval(-1)).day ?? from)
            let first = max(0, from), last = min(days.count - 1, max(to, from))
            guard first <= last else { continue }
            let lane = lanes.firstIndex { $0 < first } ?? lanes.count
            if lane == lanes.count { lanes.append(last) } else { lanes[lane] = last }
            bars.append(Bar(id: item.id, occurrence: item.occurrence, first: first, last: last, lane: lane))
        }
        return bars
    }

    /// Always there, even without events: a double click in it makes one.
    private func allDayStrip(_ days: [Date]) -> some View {
        let editor = calendar.editor, preview = editor.preview
        let bars = bars(days, preview: preview)
        let rows = (bars.map(\.lane).max() ?? 0) + 1
        return HStack(spacing: 0) {
            Text("all-day")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: Metrics.gutter - Theme.Space.s, alignment: .trailing)
                .padding(.trailing, Theme.Space.s)
            GeometryReader { geometry in
                let width = geometry.size.width / CGFloat(max(days.count, 1))
                let index = { (x: CGFloat) in min(max(Int((x / width).rounded(.down)), 0), days.count - 1) }
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture(count: 2).onEnded { editor.newAllDayEvent(on: days[index($0.location.x)]) })
                    ForEach(bars) { bar in
                        Group {
                            if let occurrence = bar.occurrence {
                                EventBlock(calendar: calendar, occurrence: occurrence, place: "all-day", isBar: true)
                                    .highPriorityGesture(
                                        DragGesture(minimumDistance: Metrics.dragDistance, coordinateSpace: .named(Self.stripSpace))
                                            .onChanged { editor.move(occurrence, days: index($0.location.x) - index($0.startLocation.x)) }
                                            .onEnded { _ in Task { await editor.drop() } },
                                        including: editor.canEdit(occurrence) ? .all : .subviews)
                            } else if let preview {
                                EventGhost(calendar: calendar, preview: preview)
                            }
                        }
                        .frame(width: width * CGFloat(bar.last - bar.first + 1) - 4, height: Metrics.barHeight)
                        .offset(x: width * CGFloat(bar.first) + 2, y: CGFloat(bar.lane) * (Metrics.barHeight + Metrics.barGap))
                    }
                }
                .coordinateSpace(.named(Self.stripSpace))
            }
            .frame(height: CGFloat(rows) * (Metrics.barHeight + Metrics.barGap))
        }
        .padding(.bottom, Theme.Space.xs)
    }

    // MARK: - Hours

    private var hourLabels: some View {
        VStack(spacing: 0) {
            ForEach(0..<24, id: \.self) { hour in
                Text(hour == 0 ? "" : hourTitle(hour))
                    .font(Theme.Font.caption)
                    .monospacedDigit()
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(width: Metrics.gutter - Theme.Space.s, height: Metrics.hourHeight, alignment: .topTrailing)
                    // The label sits on its line, not under it.
                    .offset(y: -6)
                    .id(hour)
            }
        }
        .padding(.trailing, Theme.Space.s)
    }

    private func hourTitle(_ hour: Int) -> String {
        let date = calendar.calendar.date(bySettingHour: hour, minute: 0, second: 0, of: calendar.anchor) ?? calendar.anchor
        return date.formatted(.dateTime.hour())
    }

    private var hourLines: some View {
        VStack(spacing: 0) {
            ForEach(0..<24, id: \.self) { _ in
                Hairline().frame(height: Metrics.hourHeight, alignment: .top)
            }
        }
        .padding(.leading, Metrics.gutter)
    }

    // MARK: - One day

    private struct Placed: Identifiable {
        var occurrence: EventOccurrence
        /// Minutes from the start of the day.
        var start: Double
        var length: Double
        /// The event ends on this day, not later.
        var isEnd: Bool
        var column = 0
        var columns = 1
        var id: String { occurrence.id }
    }

    private struct DayColumn: View {
        let calendar: CalendarModel
        let day: Date

        var body: some View {
            let placed = Self.layout(calendar.occurrences(on: day).filter { !$0.isAllDay }, day: day, calendar: calendar.calendar)
            let editor = calendar.editor
            GeometryReader { geometry in
                let width = geometry.size.width - 6
                ZStack(alignment: .topLeading) {
                    // The empty part of the day: a double click makes an hour, a drag draws an event.
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: Metrics.dragDistance)
                            .onChanged { editor.draw(on: day, from: Self.minutes($0.startLocation.y), to: Self.minutes($0.location.y)) }
                            .onEnded { _ in Task { await editor.drop() } })
                        .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { editor.newEvent(on: day, minute: Self.minutes($0.location.y)) })
                    ForEach(placed) { item in
                        let slot = width / CGFloat(item.columns)
                        let height = max(item.length, Metrics.minimumMinutes) / 60 * Metrics.hourHeight
                        let canEdit = editor.canEdit(item.occurrence)
                        // The lower edge can be dragged where the event really ends.
                        let resizeHeight = canEdit && item.isEnd ? min(Metrics.resizeHeight, height / 3) : 0
                        let bottom = item.start / 60 * Metrics.hourHeight + height
                        let place = "\(day.timeIntervalSince1970)"
                        EventBlock(calendar: calendar, occurrence: item.occurrence, place: place, showsTime: height >= 34)
                            .overlay(alignment: .bottom) {
                                if resizeHeight > 0 {
                                    Color.clear
                                        .frame(height: resizeHeight)
                                        .contentShape(Rectangle())
                                        .pointerStyle(.frameResize(position: .bottom))
                                        .onTapGesture { calendar.selection = item.occurrence.id + "@" + place }
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(width: max(slot - 2, 8), height: max(height - 2, 14))
                            .highPriorityGesture(
                                DragGesture(minimumDistance: Metrics.dragDistance, coordinateSpace: .named(TimeGridView.gridSpace))
                                    .onChanged { value in
                                        let minutes = Self.minutes(value.translation.height)
                                        if value.startLocation.y >= bottom - resizeHeight - 2 {
                                            editor.resize(item.occurrence, on: day, minutes: minutes)
                                        } else {
                                            let days = column(at: value.location.x, geometry.size.width) - column(at: value.startLocation.x, geometry.size.width)
                                            editor.move(item.occurrence, days: days, minutes: minutes)
                                        }
                                    }
                                    .onEnded { _ in Task { await editor.drop() } },
                                including: canEdit ? .all : .subviews)
                            .offset(x: 2 + slot * CGFloat(item.column), y: item.start / 60 * Metrics.hourHeight + 1)
                    }
                    if let preview = editor.preview, !preview.isAllDay, let ghost = Self.place(preview.start, preview.end, day: day, calendar: calendar.calendar) {
                        let height = max(ghost.length, Metrics.minimumMinutes) / 60 * Metrics.hourHeight
                        EventGhost(calendar: calendar, preview: preview, showsTime: height >= 34)
                            .frame(width: max(width - 2, 8), height: max(height - 2, 14))
                            .offset(x: 2, y: ghost.start / 60 * Metrics.hourHeight + 1)
                    }
                    if calendar.isToday(day) { NowLine(calendar: calendar, day: day, hourHeight: Metrics.hourHeight) }
                }
            }
            .background(calendar.isToday(day) ? Theme.Palette.accentSoft.opacity(0.18) : .clear)
            .overlay(alignment: .leading) { Hairline(vertical: true) }
        }

        private static func minutes(_ y: CGFloat) -> Double { y / Metrics.hourHeight * 60 }

        /// Which of the days on the screen is at this place of the grid.
        private func column(at x: CGFloat, _ width: CGFloat) -> Int {
            let index = Int(((x - Metrics.gutter) / max(width, 1)).rounded(.down))
            return min(max(index, 0), calendar.days.count - 1)
        }

        /// The part of a span that falls on the day, in minutes from its start. nil: none.
        private static func place(_ from: Date, _ to: Date, day: Date, calendar: Calendar) -> (start: Double, length: Double)? {
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) ?? day
            guard from < dayEnd, to > day || from >= day else { return nil }
            let start = max(from, day), end = min(to, dayEnd)
            // By the clock, so that a day with a clock change still puts 10:00 at 10:00.
            let parts = calendar.dateComponents([.hour, .minute], from: start)
            return (Double((parts.hour ?? 0) * 60 + (parts.minute ?? 0)), max(0, end.timeIntervalSince(start) / 60))
        }

        /// Events of one day side by side where they overlap: each group of overlapping events shares the width.
        static func layout(_ items: [EventOccurrence], day: Date, calendar: Calendar) -> [Placed] {
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) ?? day
            var pending = items.compactMap { item in
                place(item.start, item.end, day: day, calendar: calendar).map {
                    Placed(occurrence: item, start: $0.start, length: $0.length, isEnd: item.end <= dayEnd)
                }
            }.sorted { ($0.start, -$0.length, $0.id) < ($1.start, -$1.length, $1.id) }

            var result: [Placed] = []
            var group: [Placed] = []
            var columnEnds: [Double] = []
            var groupEnd = 0.0
            func flush() {
                for index in group.indices { group[index].columns = columnEnds.count }
                result += group
                group = []; columnEnds = []
            }
            for index in pending.indices {
                let end = pending[index].start + max(pending[index].length, Metrics.minimumMinutes)
                if !group.isEmpty, pending[index].start >= groupEnd { flush() }
                let column = columnEnds.firstIndex { $0 <= pending[index].start } ?? columnEnds.count
                if column == columnEnds.count { columnEnds.append(end) } else { columnEnds[column] = end }
                pending[index].column = column
                groupEnd = group.isEmpty ? end : max(groupEnd, end)
                group.append(pending[index])
            }
            flush()
            return result
        }
    }

    /// The current time across today's column.
    private struct NowLine: View {
        let calendar: CalendarModel
        let day: Date
        let hourHeight: CGFloat

        var body: some View {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                let parts = calendar.calendar.dateComponents([.hour, .minute], from: context.date)
                let y = CGFloat((parts.hour ?? 0) * 60 + (parts.minute ?? 0)) / 60 * hourHeight
                HStack(spacing: 0) {
                    Circle().fill(Theme.Palette.danger).frame(width: 7, height: 7)
                    Rectangle().fill(Theme.Palette.danger).frame(height: 1.5)
                }
                .offset(x: -3, y: y - 3.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}
