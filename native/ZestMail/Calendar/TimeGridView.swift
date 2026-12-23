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
    }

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
        var occurrence: EventOccurrence
        var first: Int
        var last: Int
        var lane: Int
        var id: String { occurrence.id }
    }

    /// All-day events as bars across the days they cover, packed into as few rows as possible.
    private func bars(_ days: [Date]) -> [Bar] {
        guard let origin = days.first else { return [] }
        let cal = calendar.calendar
        var lanes: [Int] = []
        var bars: [Bar] = []
        let items = calendar.occurrences.filter(\.isAllDay).sorted { ($0.start, $1.end) < ($1.start, $0.end) }
        for item in items {
            let from = cal.dateComponents([.day], from: origin, to: item.start).day ?? 0
            let to = (cal.dateComponents([.day], from: origin, to: item.end.addingTimeInterval(-1)).day ?? from)
            let first = max(0, from), last = min(days.count - 1, max(to, from))
            guard first <= last else { continue }
            let lane = lanes.firstIndex { $0 < first } ?? lanes.count
            if lane == lanes.count { lanes.append(last) } else { lanes[lane] = last }
            bars.append(Bar(occurrence: item, first: first, last: last, lane: lane))
        }
        return bars
    }

    @ViewBuilder
    private func allDayStrip(_ days: [Date]) -> some View {
        let bars = bars(days)
        if !bars.isEmpty {
            let rows = (bars.map(\.lane).max() ?? 0) + 1
            HStack(spacing: 0) {
                Text("all-day")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(width: Metrics.gutter - Theme.Space.s, alignment: .trailing)
                    .padding(.trailing, Theme.Space.s)
                GeometryReader { geometry in
                    let width = geometry.size.width / CGFloat(max(days.count, 1))
                    ForEach(bars) { bar in
                        EventBlock(calendar: calendar, occurrence: bar.occurrence, place: "all-day", isBar: true)
                            .frame(width: width * CGFloat(bar.last - bar.first + 1) - 4, height: Metrics.barHeight)
                            .offset(x: width * CGFloat(bar.first) + 2, y: CGFloat(bar.lane) * (Metrics.barHeight + Metrics.barGap))
                    }
                }
                .frame(height: CGFloat(rows) * (Metrics.barHeight + Metrics.barGap))
            }
            .padding(.bottom, Theme.Space.xs)
        }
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
        var column = 0
        var columns = 1
        var id: String { occurrence.id }
    }

    private struct DayColumn: View {
        let calendar: CalendarModel
        let day: Date

        var body: some View {
            let placed = Self.layout(calendar.occurrences(on: day).filter { !$0.isAllDay }, day: day, calendar: calendar.calendar)
            GeometryReader { geometry in
                let width = geometry.size.width - 6
                ZStack(alignment: .topLeading) {
                    ForEach(placed) { item in
                        let slot = width / CGFloat(item.columns)
                        let height = max(item.length, Metrics.minimumMinutes) / 60 * Metrics.hourHeight
                        EventBlock(calendar: calendar, occurrence: item.occurrence, place: "\(day.timeIntervalSince1970)",
                                   showsTime: height >= 34)
                            .frame(width: max(slot - 2, 8), height: max(height - 2, 14))
                            .offset(x: 2 + slot * CGFloat(item.column), y: item.start / 60 * Metrics.hourHeight + 1)
                    }
                    if calendar.isToday(day) { NowLine(calendar: calendar, day: day, hourHeight: Metrics.hourHeight) }
                }
            }
            .background(calendar.isToday(day) ? Theme.Palette.accentSoft.opacity(0.18) : .clear)
            .overlay(alignment: .leading) { Hairline(vertical: true) }
        }

        /// Events of one day side by side where they overlap: each group of overlapping events shares the width.
        static func layout(_ items: [EventOccurrence], day: Date, calendar: Calendar) -> [Placed] {
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) ?? day
            var pending = items.map { item -> Placed in
                let start = max(item.start, day), end = min(item.end, dayEnd)
                // By the clock, so that a day with a clock change still puts 10:00 at 10:00.
                let parts = calendar.dateComponents([.hour, .minute], from: start)
                return Placed(occurrence: item, start: Double((parts.hour ?? 0) * 60 + (parts.minute ?? 0)),
                              length: max(0, end.timeIntervalSince(start) / 60))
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
