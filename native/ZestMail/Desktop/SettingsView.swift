import SwiftUI
import ZestStore

/// The settings window (⌘,). Every change is saved and takes effect at once.
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettingsView(preferences: model.preferences, loginItem: model.loginItem) }
            Tab("Accounts", systemImage: "at") { AccountsSettingsView(model: model) }
            Tab("Reading", systemImage: "envelope.open") { ReadingSettingsView(preferences: model.preferences, sessions: model.sessions) }
            Tab("Composing", systemImage: "square.and.pencil") { ComposingSettingsView(preferences: model.preferences, sessions: model.sessions) }
            Tab("Smart Inbox", systemImage: "sparkles") { SmartInboxSettingsView(sessions: model.sessions, onScreen: model.session?.id) }
            // There is none until the database is open.
            if let calendar = model.calendar {
                Tab("Calendar", systemImage: "calendar") { CalendarSettingsView(calendar: calendar) }
            }
            Tab("Shortcuts", systemImage: "keyboard") { ShortcutsSettingsView(preferences: model.preferences) }
        }
    }
}

// MARK: - The look of the tabs

enum SettingsLayout {
    static let width: CGFloat = 600
    /// A tab with more in it than fits scrolls.
    static let maxHeight: CGFloat = 600
}

extension View {
    /// The look of one tab.
    /// - Parameter scrolls: there may be more in it than fits on the screen.
    func settingsForm(scrolls: Bool = false) -> some View {
        self
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .tint(Theme.Palette.accent)
            .background(Theme.Palette.listBackground)
            .frame(width: SettingsLayout.width)
            .frame(height: scrolls ? SettingsLayout.maxHeight : nil)
            .fixedSize(horizontal: false, vertical: !scrolls)
    }
}

/// An explanation under a section.
struct SettingsNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Theme.Font.small)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Which mailbox the settings below are about. With a single one there is nothing to choose.
struct SettingsMailboxPicker: View {
    let sessions: [MailSession]
    @Binding var selection: AccountID?

    var body: some View {
        if sessions.count > 1 {
            Picker("Mailbox", selection: $selection) {
                ForEach(sessions) { Text($0.name.text).tag(AccountID?.some($0.accountID)) }
            }
        }
    }
}

extension [MailSession] {
    /// The chosen mailbox, or the first one: the chosen one may have been signed out of.
    @MainActor func chosen(_ id: AccountID?) -> MailSession? { first { $0.accountID == id } ?? first }
}

/// Addresses that can be removed one by one. A long list scrolls inside its section.
struct SettingsAddressList: View {
    let addresses: [String]
    /// For the button of every row, such as "Remove from VIPs".
    let removeHelp: String
    let remove: (String) -> Void

    private static let rowHeight: CGFloat = 34, visibleRows = 5

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(addresses, id: \.self) { address in
                    HStack(spacing: Theme.Space.s) {
                        SenderAvatar(address: .init(email: address), size: 22)
                        Text(address)
                            .font(Theme.Font.body)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(address)
                        Spacer(minLength: Theme.Space.s)
                        PlainIconButton(systemImage: "minus.circle", help: "\(removeHelp): \(address)", tint: Theme.Palette.textTertiary) { remove(address) }
                    }
                    .frame(height: Self.rowHeight)
                    .overlay(alignment: .top) { if address != addresses.first { Hairline() } }
                }
            }
        }
        .scrollDisabled(addresses.count <= Self.visibleRows)
        .frame(height: Self.rowHeight * CGFloat(min(addresses.count, Self.visibleRows)))
    }
}

/// Shown instead of the settings that need a mailbox.
struct SettingsWithoutMailbox: View {
    let systemImage: String
    let message: String

    var body: some View {
        StateMessage(systemImage: systemImage, title: "No Accounts", message: message)
            .frame(width: SettingsLayout.width, height: 220)
            .background(Theme.Palette.listBackground)
    }
}
