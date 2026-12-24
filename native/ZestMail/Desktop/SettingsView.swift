import SwiftUI

/// The sections of the settings window, in the order of its navigation.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, accounts, reading, composing, smartInbox, calendar, shortcuts

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .accounts: "Accounts"
        case .reading: "Reading"
        case .composing: "Composing"
        case .smartInbox: "Smart Inbox"
        case .calendar: "Calendar"
        case .shortcuts: "Shortcuts"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .accounts: "at"
        case .reading: "envelope.open"
        case .composing: "square.and.pencil"
        case .smartInbox: "sparkles"
        case .calendar: "calendar"
        case .shortcuts: "keyboard"
        }
    }
}

/// The settings window (⌘,): the sections on the left, the chosen one on the right. Every change is saved and takes effect
/// at once.
struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            navigation
            Hairline(vertical: true)
            VStack(spacing: 0) {
                WindowDragArea().frame(height: SettingsLayout.titleBarHeight)
                content
                    // A section starts from its top.
                    .id(model.settingsPane)
            }
            .background(Theme.Palette.card)
        }
        .ignoresSafeArea()
        .frame(minWidth: SettingsLayout.minSize.width, maxWidth: .infinity, minHeight: SettingsLayout.minSize.height, maxHeight: .infinity)
        .tint(Theme.Palette.accent)
        // Not on the screen: for the Window menu and VoiceOver.
        .navigationTitle(model.settingsPane.title)
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }

    private var navigation: some View {
        VStack(spacing: SettingsLayout.navigationSpacing) {
            ForEach(SettingsPane.allCases) { pane in
                NavigationRow(pane: pane, isSelected: model.settingsPane == pane) { model.settingsPane = pane }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.top, SettingsLayout.navigationTop)
        .frame(width: SettingsLayout.navigationWidth)
        .background { WindowDragArea() }
        .background(Theme.Palette.listBackground)
    }

    @ViewBuilder private var content: some View {
        switch model.settingsPane {
        case .general: GeneralSettingsView(preferences: model.preferences, loginItem: model.loginItem, mailHandler: model.mailHandler, sessions: model.sessions)
        case .accounts: AccountsSettingsView(model: model)
        case .reading: ReadingSettingsView(preferences: model.preferences, sessions: model.sessions)
        case .composing: ComposingSettingsView(preferences: model.preferences, sessions: model.sessions, contacts: model.contacts)
        case .smartInbox: SmartInboxSettingsView(sessions: model.sessions, onScreen: model.session?.id) {
                model.showMainWindow()
                model.signInAgain(to: $0)
            }
        case .calendar:
            // There is none until the database is open.
            if let calendar = model.calendar {
                CalendarSettingsView(calendar: calendar)
            } else {
                SettingsPage(.calendar) { SettingsNote("The calendar isn’t open yet.") }
            }
        case .shortcuts: ShortcutsSettingsView(preferences: model.preferences)
        }
    }
}

private struct NavigationRow: View {
    let pane: SettingsPane
    let isSelected: Bool
    let choose: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Theme.Space.s + Theme.Space.xxs) {
                Image(systemName: pane.systemImage)
                    .font(Theme.Font.icon)
                    .foregroundStyle(isSelected ? Theme.Palette.textPrimary : Theme.Palette.textTertiary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(pane.title)
                    .font(isSelected ? Theme.Font.bodyMedium : Theme.Font.body)
                    .foregroundStyle(isSelected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
            .frame(height: SettingsLayout.navigationRowHeight)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                .fill(isSelected ? Theme.Palette.field : isHovered ? Theme.Palette.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
