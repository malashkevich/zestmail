import SwiftUI
import ZestCore

/// Under the guests in the editor: who is busy at the time of the event, their working day, and better times.
struct GuestTimesView: View {
    let calendar: CalendarModel
    let times: GuestTimesModel

    private enum Metrics {
        static let rowHeight: CGFloat = 20
        static let barHeight: CGFloat = 12
        static let names: CGFloat = 112
        static let hours: CGFloat = 14
        static let rows = 6
    }

    var body: some View {
        let guests = times.guests, shown = Array(guests.prefix(Metrics.rows))
        VStack(alignment: .leading, spacing: 6) {
            if let problem = times.problem {
                Text(problem)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Without an answer there is nothing but the reason to show.
            if times.problem == nil || guests.contains(where: { $0.state != .checking }) {
                let isBusy = guests.contains { $0.state == .busy }
                Text(GuestTimesModel.summary(guests))
                    .font(Theme.Font.smallMedium)
                    .foregroundStyle(isBusy ? Theme.Palette.flagText : Theme.Palette.textSecondary)
                HStack(alignment: .top, spacing: Theme.Space.s) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(shown) { name($0).frame(height: Metrics.rowHeight) }
                    }
                    .frame(width: Metrics.names, alignment: .leading)
                    .padding(.top, Metrics.hours)
                    strip(shown)
                }
                if guests.count > shown.count {
                    Text("and \(guests.count - shown.count) more").foregroundStyle(Theme.Palette.textTertiary)
                }
                // Someone still being asked about could turn out to be busy then.
                if isBusy, !guests.contains(where: { $0.state == .checking }) { suggestions }
            }
        }
        .font(Theme.Font.small)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Guests

    private func name(_ guest: GuestTimesModel.Guest) -> some View {
        let (mark, tint, word): (String, Color, String) = switch guest.state {
        case .checking: ("circle.dotted", Theme.Palette.textTertiary, "checking")
        case .free: ("checkmark.circle.fill", Theme.Palette.accent, "free")
        case .busy: ("minus.circle.fill", Theme.Palette.flag, "busy")
        case .unknown: ("questionmark.circle", Theme.Palette.textTertiary, "availability unknown")
        }
        return HStack(spacing: 5) {
            Image(systemName: mark).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint).frame(width: 14)
            Text(guest.name).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
        }
        .help("\(guest.name): \(word)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(guest.name), \(word)")
    }

    // MARK: - The day

    /// The working hours of the day the event starts on, longer if the event is outside them. Whole hours.
    private var day: DateInterval {
        let system = calendar.calendar, slot = times.slot, start = system.startOfDay(for: slot.start)
        let midnight = system.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let hours = calendar.preferences.workingHours.interval(on: start, in: system) ?? DateInterval(start: start, end: midnight)
        let from = min(hours.start, system.dateInterval(of: .hour, for: slot.start)?.start ?? slot.start)
        var to = max(hours.end, min(slot.end, midnight))
        if let hour = system.dateInterval(of: .hour, for: to), hour.start < to { to = min(hour.end, midnight) }
        return DateInterval(start: from, end: max(to, from.addingTimeInterval(3600)))
    }

    private func strip(_ guests: [GuestTimesModel.Guest]) -> some View {
        let day = day, slot = times.slot
        return GeometryReader { geometry in
            let width = geometry.size.width
            let x = { (date: Date) in min(max(date.timeIntervalSince(day.start) / day.duration, 0), 1) * width }
            ZStack(alignment: .topLeading) {
                ForEach(labels(day), id: \.self) { hour in
                    Text(hour.formatted(.dateTime.hour()))
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .fixedSize()
                        .offset(x: x(hour))
                }
                ForEach(Array(guests.enumerated()), id: \.element.id) { index, guest in
                    row(guest, day: day, width: width, x: x)
                        .offset(y: Metrics.hours + CGFloat(index) * Metrics.rowHeight)
                }
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Theme.Palette.accent, lineWidth: 1.5)
                    .frame(width: max(x(slot.end) - x(slot.start), 4), height: CGFloat(guests.count) * Metrics.rowHeight)
                    .offset(x: x(slot.start), y: Metrics.hours)
            }
        }
        .frame(height: Metrics.hours + CGFloat(guests.count) * Metrics.rowHeight)
        // Everything it says is said by the names.
        .accessibilityHidden(true)
    }

    private func row(_ guest: GuestTimesModel.Guest, day: DateInterval, width: CGFloat, x: @escaping (Date) -> CGFloat) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 3).fill(Theme.Palette.field).opacity(guest.state == .unknown ? 0.5 : 1).frame(height: Metrics.barHeight)
            if guest.state == .unknown {
                // At the end that is farther from the outline of the event.
                let isAtEnd = times.slot.start.timeIntervalSince(day.start) < day.duration / 2
                Text("Not shared")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .padding(.horizontal, 6)
                    .frame(width: width, alignment: isAtEnd ? .trailing : .leading)
            }
            ForEach(guest.busy.filter { $0.start < day.end && day.start < $0.end }, id: \.self) { time in
                RoundedRectangle(cornerRadius: 3)
                    .fill(Theme.Palette.textTertiary.opacity(0.55))
                    .frame(width: max(x(time.end) - x(time.start) - 1, 2), height: Metrics.barHeight)
                    .offset(x: x(time.start))
            }
        }
        .frame(width: width, height: Metrics.rowHeight, alignment: .leading)
    }

    /// Every third hour, except for one that would stick out at the end.
    private func labels(_ day: DateInterval) -> [Date] {
        stride(from: 0, to: day.duration - 3600, by: 3 * 3600).map { day.start.addingTimeInterval($0) }
    }

    // MARK: - Better times

    @ViewBuilder
    private var suggestions: some View {
        let found = times.suggestions
        if found.isEmpty {
            Text("No time in the next week suits everyone.").foregroundStyle(Theme.Palette.textTertiary)
        } else {
            HStack(spacing: 6) {
                ForEach(found, id: \.self) { slot in
                    Button(title(slot)) { times.choose(slot) }
                        .buttonStyle(SubtleButtonStyle())
                        .monospacedDigit()
                        .help("Move the event to \(EventText.when(.timed(start: slot.start, end: slot.end, timeZone: nil), calendar.calendar))")
                }
            }
            .lineLimit(1)
            .padding(.top, 2)
        }
    }

    private func title(_ slot: DateInterval) -> String {
        if calendar.calendar.isDate(slot.start, inSameDayAs: times.slot.start) { return "\(EventText.time(slot.start)) – \(EventText.time(slot.end))" }
        return "\(slot.start.formatted(.dateTime.weekday(.abbreviated).day())), \(EventText.time(slot.start))"
    }
}
