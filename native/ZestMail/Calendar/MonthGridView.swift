import SwiftUI
import ZestStore

/// Six weeks around the month: a few events per day, the rest behind "more".
struct MonthGridView: View {
    let calendar: CalendarModel

    private enum Metrics {
        static let lineHeight: CGFloat = 19
        static let numberHeight: CGFloat = 28
    }

    private static let space = "calendar.month"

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
                let cellSize = CGSize(width: max(geometry.size.width / 7, 1), height: max(cellHeight, 1))
                let lines = max(1, Int((cellHeight - Metrics.numberHeight - 4) / Metrics.lineHeight))
                VStack(spacing: 0) {
                    ForEach(0..<rows, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(days[(row * 7)..<(row * 7 + 7)], id: \.self) { day in
                                cell(day, lines: lines, size: cellSize)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                    .overlay(alignment: .leading) { Hairline(vertical: true) }
                            }
                        }
                        .frame(height: cellHeight)
                        .overlay(alignment: .bottom) { Hairline() }
                    }
                }
                .coordinateSpace(.named(Self.space))
            }
        }
    }

    /// The index of the day at this place of the grid.
    private static func index(at point: CGPoint, _ size: CGSize) -> Int {
        let column = min(max(Int((point.x / size.width).rounded(.down)), 0), 6)
        return min(max(Int((point.y / size.height).rounded(.down)), 0), 5) * 7 + column
    }

    private func isTarget(_ day: Date) -> Bool {
        guard let preview = calendar.editor.preview else { return false }
        let end = calendar.calendar.date(byAdding: .day, value: 1, to: day) ?? day
        return preview.start < end && (preview.end > day || preview.start >= day)
    }

    private func cell(_ day: Date, lines: Int, size: CGSize) -> some View {
        let items = calendar.occurrences(on: day).sorted { ($0.isAllDay ? 0 : 1, $0.start, $0.id) < ($1.isAllDay ? 0 : 1, $1.start, $1.id) }
        let shown = items.count > lines ? Array(items.prefix(max(lines - 1, 0))) : items
        let editor = calendar.editor, isTarget = isTarget(day)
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
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.space))
                            .onChanged { editor.move(item, days: Self.index(at: $0.location, size) - Self.index(at: $0.startLocation, size)) }
                            .onEnded { _ in Task { await editor.drop() } },
                        including: editor.canEdit(item) ? .all : .subviews)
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
        .background {
            // Behind the events: a double click on one of them is not a new event.
            Rectangle()
                .fill(isTarget ? Theme.Palette.accentSoft : isToday ? Theme.Palette.accentSoft.opacity(0.18) : .clear)
                .overlay { if isTarget { Rectangle().strokeBorder(Theme.Palette.accent, lineWidth: 1.5) } }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { editor.newAllDayEvent(on: day) }
        }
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
        .opacity(calendar.editor.draggedID == occurrence.id ? 0.4 : 1)
        .onHover { isHovered = $0 }
        .popover(isPresented: isOpen, arrowEdge: .trailing) { EventCard(calendar: calendar, occurrence: occurrence) }
        .accessibilityLabel("\(EventText.title(occurrence)), \(occurrence.isAllDay ? "all day" : EventText.time(occurrence.start))")
        .accessibilityActions {
            if calendar.editor.canEdit(occurrence) {
                Button("Edit") { Task { await calendar.editor.edit(occurrence) } }
                Button("Delete") { Task { await calendar.editor.delete(occurrence) } }
            }
        }
    }
}
