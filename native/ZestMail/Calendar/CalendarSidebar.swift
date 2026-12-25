import SwiftUI
import ZestEngine
import ZestStore

/// Mail or Calendar: the switch at the top of the sidebar.
struct SectionSwitch: View {
    let model: AppModel
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 2) {
            item(.mail, "Mail", "envelope", key: "⌥⌘1")
            item(.calendar, "Calendar", "calendar", key: "⌥⌘2", waiting: model.calendar?.unansweredCount ?? 0)
        }
        .segmentHighlight(model.section, in: namespace, fill: Theme.Palette.sidebarSelected, hasShadow: false)
        .padding(2)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.sidebarControl))
    }

    private func item(_ section: AppModel.Section, _ title: String, _ systemImage: String, key: String, waiting: Int = 0) -> some View {
        let isSelected = model.section == section
        return Button { model.section = section } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(isSelected ? Theme.Palette.zest : Theme.Palette.sidebarSecondary)
                    .pointerMotion(Motion.quick, value: isSelected)
                Text(title)
                    .font(Theme.Font.smallMedium)
                    .foregroundStyle(isSelected ? Theme.Palette.sidebarTextStrong : Theme.Palette.sidebarText)
                if waiting > 0 {
                    // Lime is for new mail; this can wait.
                    Text("\(waiting)")
                        .font(Theme.Font.count)
                        .foregroundStyle(Theme.Palette.sidebarTextStrong)
                        .contentTransition(.numericText(value: Double(waiting)))
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16, maxHeight: 16)
                        .background(Capsule().fill(Theme.Palette.sidebarControl))
                        .motion(Motion.standard, value: waiting)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .contentShape(Rectangle())
            .segment(section, in: namespace)
        }
        .buttonStyle(FlatButtonStyle(hover: isSelected ? .clear : Theme.Palette.sidebarHover, pressed: isSelected ? .clear : Theme.Palette.sidebarHover))
        .help(ActionHint.text(title, key: key) + (waiting > 0 ? " — \(waitingText(waiting))" : ""))
        .accessibilityLabel(title)
        .accessibilityValue(waiting > 0 ? waitingText(waiting) : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func waitingText(_ count: Int) -> String { "\(count) invitation\(count == 1 ? "" : "s") waiting for your answer" }
}

/// The sidebar while the calendar is on the screen: a month to jump around, then every calendar with its colour.
struct CalendarSidebar: View {
    let model: AppModel
    let calendar: CalendarModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                MiniMonth(calendar: calendar)
                    .padding(.horizontal, Theme.Space.xs)
                    .padding(.top, Theme.Space.s)
                ForEach(calendar.calendarGroups, id: \.account) { group in
                    Text(group.email)
                        .font(Theme.Font.sidebarSection)
                        .foregroundStyle(Theme.Palette.sidebarSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                        .padding(.top, Theme.Space.l)
                        .padding(.bottom, Theme.Space.xs + Theme.Space.xxs)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.calendars) { item in
                        CalendarRow(calendar: calendar, item: item)
                    }
                }
            }
            .padding(.horizontal, Theme.Space.s)
            .padding(.bottom, Theme.Space.l)
        }
        .scrollIndicators(.never)
        .overlay {
            if calendar.isLoading { ProgressView().controlSize(.small) }
        }
    }
}

private struct CalendarRow: View {
    let calendar: CalendarModel
    let item: CalendarInfo

    var body: some View {
        let color = CalendarModel.color(of: item)
        Button { calendar.setVisible(item, !item.isVisible) } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(item.isVisible ? color : .clear)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(color, lineWidth: 1.5))
                    .overlay {
                        if item.isVisible {
                            Image(systemName: "checkmark").font(.system(size: 8, weight: .heavy)).foregroundStyle(.black.opacity(0.75))
                                .transition(.mark)
                        }
                    }
                    .frame(width: 14, height: 14)
                    .motion(Motion.quick, value: item.isVisible)
                // The account's own calendar is named after its address, which is the section title already.
                Text(item.isPrimary && item.name == item.accountEmail ? "My calendar" : item.name)
                    .font(Theme.Font.sidebarRow)
                    .foregroundStyle(item.isVisible ? Theme.Palette.sidebarText : Theme.Palette.sidebarSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
            .frame(height: 30)
        }
        .buttonStyle(FlatButtonStyle.sidebar())
        .help(item.isVisible ? "Hide \(item.name)" : "Show \(item.name)")
        .accessibilityLabel(item.name)
        .accessibilityValue(item.isVisible ? "Shown" : "Hidden")
    }
}

/// A small month: a click on a day shows it on the grid.
private struct MiniMonth: View {
    let calendar: CalendarModel
    /// The month on show; it follows the grid, and the arrows move it on their own.
    @State private var month: Date?

    var body: some View {
        let cal = calendar.calendar
        let shown = month ?? calendar.monthStart(of: calendar.anchor)
        let first = calendar.weekStart(of: shown)
        let days = (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: first) }
        let window = calendar.window
        VStack(spacing: 4) {
            HStack(spacing: 0) {
                Text(shown.formatted(.dateTime.month(.wide).year()))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.Palette.sidebarTextStrong)
                Spacer(minLength: 0)
                arrow("chevron.left", "Previous month") { month = cal.date(byAdding: .month, value: -1, to: shown) }
                arrow("chevron.right", "Next month") { month = cal.date(byAdding: .month, value: 1, to: shown) }
            }
            .padding(.leading, 6)
            HStack(spacing: 0) {
                ForEach(days.prefix(7), id: \.self) { day in
                    Text(day.formatted(.dateTime.weekday(.narrow)))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.Palette.sidebarSecondary)
                        .frame(maxWidth: .infinity)
                }
            }
            ForEach(0..<6, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(days[(row * 7)..<(row * 7 + 7)], id: \.self) { day in
                        let isToday = calendar.isToday(day)
                        let isShown = window.contains(day) && day < window.end
                        Button { calendar.show(day) } label: {
                            Text(day.formatted(.dateTime.day()))
                                .font(.system(size: 11, weight: isToday ? .bold : .medium).monospacedDigit())
                                .foregroundStyle(isToday ? Theme.Palette.onZest
                                    : cal.isDate(day, equalTo: shown, toGranularity: .month) ? Theme.Palette.sidebarText : Theme.Palette.sidebarSecondary.opacity(0.6))
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(isToday ? Theme.Palette.zest : .clear))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(FlatButtonStyle.sidebar(radius: 6))
                        .background(isShown && calendar.mode != .month ? Theme.Palette.sidebarControl : .clear)
                        .accessibilityLabel(day.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        // The grid moved (arrows, Today, a key): show its month again.
        .onChange(of: calendar.anchor) { month = nil }
    }

    private func arrow(_ systemImage: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(FlatButtonStyle(text: Theme.Palette.sidebarSecondary, litText: Theme.Palette.sidebarTextStrong,
                                     hover: Theme.Palette.sidebarHover, pressed: Theme.Palette.sidebarSelected))
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The line at the bottom of the sidebar while the calendar is on the screen.
struct CalendarStatusLine: View {
    let calendar: CalendarModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            HStack(spacing: Theme.Space.s) {
                if calendar.isSyncing {
                    ProgressView().controlSize(.mini).frame(width: 14)
                } else if isOffline {
                    Image(systemName: "wifi.slash").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.flag).frame(width: 14)
                } else {
                    Circle().fill(Theme.Palette.zest).frame(width: 6, height: 6).frame(width: 14)
                }
                Text(text(now: context.date))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Palette.sidebarSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.l)
        }
        .frame(height: 36)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Hairline(color: Theme.Palette.sidebarHairline) }
    }

    private var isOffline: Bool { calendar.statuses.values.contains { $0.problem == .offline } }

    private func text(now: Date) -> String {
        if calendar.isSyncing { return "Updating calendars…" }
        if isOffline { return "Offline" }
        guard let last = calendar.lastSyncedAt else { return calendar.hasAccounts ? "Not updated yet" : "No calendars" }
        let minutes = Int(now.timeIntervalSince(last) / 60)
        return minutes < 1 ? "Updated just now" : "Updated \(minutes) min ago"
    }
}
