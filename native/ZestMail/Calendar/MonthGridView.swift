import SwiftUI
import ZestStore

/// Six weeks around the month: a few events per day, the rest behind "more".
struct MonthGridView: View {
    let calendar: CalendarModel

    private enum Metrics {
        static let lineHeight: CGFloat = 19
        static let numberHeight: CGFloat = 28
    }

    var body: some View {
        let days = calendar.days
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(days.prefix(7), id: \.self) { day in
                    Text(day.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, Theme.Space.s)
                }
            }
            .frame(height: 26)
            Hairline()
            GeometryReader { geometry in
                let rows = days.count / 7
                let cellHeight = geometry.size.height / CGFloat(max(rows, 1))
                let lines = max(1, Int((cellHeight - Metrics.numberHeight - 4) / Metrics.lineHeight))
                VStack(spacing: 0) {
                    ForEach(0..<rows, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(days[(row * 7)..<(row * 7 + 7)], id: \.self) { day in
                                cell(day, lines: lines)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                    .overlay(alignment: .leading) { Hairline(vertical: true) }
                            }
                        }
                        .frame(height: cellHeight)
                        .overlay(alignment: .bottom) { Hairline() }
                    }
                }
            }
        }
    }

    private func cell(_ day: Date, lines: Int) -> some View {
        let items = calendar.occurrences(on: day).sorted { ($0.isAllDay ? 0 : 1, $0.start, $0.id) < ($1.isAllDay ? 0 : 1, $1.start, $1.id) }
        let shown = items.count > lines ? Array(items.prefix(max(lines - 1, 0))) : items
        let isToday = calendar.isToday(day), isInMonth = calendar.isInShownMonth(day)
        return VStack(alignment: .leading, spacing: 1) {
            Button { calendar.show(day, mode: .day) } label: {
                Text(day.formatted(.dateTime.day()))
                    .font(.system(size: 12.5, weight: isToday ? .bold : .medium).monospacedDigit())
                    .foregroundStyle(isToday ? Theme.Palette.onZest : isInMonth ? Theme.Palette.textPrimary : Theme.Palette.textTertiary)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Circle().fill(isToday ? Theme.Palette.zest : .clear))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 4)
            .frame(height: Metrics.numberHeight)
            .accessibilityLabel(day.formatted(.dateTime.weekday(.wide).day().month(.wide)))

            ForEach(shown) { item in
                MonthLine(calendar: calendar, occurrence: item, place: "\(day.timeIntervalSince1970)")
                    .frame(height: Metrics.lineHeight - 1)
            }
            if shown.count < items.count {
                Button { calendar.show(day, mode: .day) } label: {
                    Text("\(items.count - shown.count) more")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .padding(.leading, 8)
                        .frame(maxWidth: .infinity, minHeight: Metrics.lineHeight - 1, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 2)
        .opacity(isInMonth ? 1 : 0.7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(isToday ? Theme.Palette.accentSoft.opacity(0.18) : .clear)
    }
}

/// One event in a month cell: an all-day event is a tinted bar, a timed one is a dot, the time and the title.
private struct MonthLine: View {
    let calendar: CalendarModel
    let occurrence: EventOccurrence
    let place: String

    @State private var isHovered = false

    var body: some View {
        let look = calendar.look(of: occurrence)
        let isOpen = calendar.cardBinding(occurrence, place: place)
        Button { isOpen.wrappedValue = true } label: {
            HStack(spacing: 5) {
                if occurrence.isAllDay {
                    RoundedRectangle(cornerRadius: 1.5).fill(look.color).frame(width: 3, height: 12)
                } else {
                    Circle().strokeBorder(look.color, lineWidth: look.isOutlined ? 1.5 : 4).frame(width: 8, height: 8)
                    Text(EventText.time(occurrence.start))
                        .font(Theme.Font.caption)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .fixedSize()
                }
                Text(EventText.title(occurrence))
                    .font(Theme.Font.smallMedium)
                    .strikethrough(look.isDeclined)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 5)
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(occurrence.isAllDay ? look.fill : isHovered || isOpen.wrappedValue ? Theme.Palette.hover : .clear))
            .opacity(look.opacity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .popover(isPresented: isOpen, arrowEdge: .trailing) { EventCard(calendar: calendar, occurrence: occurrence) }
        .accessibilityLabel("\(EventText.title(occurrence)), \(occurrence.isAllDay ? "all day" : EventText.time(occurrence.start))")
    }
}
