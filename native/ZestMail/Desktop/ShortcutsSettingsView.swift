import SwiftUI
import ZestCore

/// The keys the app knows, for reference. They are handled in `ZestMailApp` (the menus), `MailSession.handleKey`,
/// `MessageListView`, `CalendarModel.handleKey` and `ComposeWindow`: keep the lists together.
struct ShortcutsSettingsView: View {
    let preferences: PreferencesModel

    private struct Shortcut: Identifiable {
        let title: String
        /// Any of these.
        let keys: [String]
        var id: String { title }

        init(_ title: String, _ keys: String...) { self.title = title; self.keys = keys }
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.l) {
            VStack(spacing: Theme.Space.l) {
                group("Mail", mail)
                group("Writing", Self.writing)
            }
            VStack(spacing: Theme.Space.l) {
                group("Everywhere", Self.everywhere)
                group("Calendar", Self.calendar)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: SettingsLayout.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.Palette.listBackground)
    }

    private var mail: [Shortcut] {
        let isSender = preferences.value.replyKey == .sender
        return [
            Shortcut("Next message", "↓", "J"), Shortcut("Previous message", "↑", "K"),
            Shortcut("Reply", isSender ? "R" : "A"), Shortcut("Reply all", isSender ? "A" : "R"), Shortcut("Forward", "F"),
            Shortcut("New message", "C"), Shortcut("Archive", "E"), Shortcut("Move to Trash", "⌫", "#"),
            Shortcut("Flag", "S"), Shortcut("Mark as read or unread", "U"), Shortcut("Search", "/"),
            Shortcut("Close message or search", "Esc"), Shortcut("Answer yes, maybe, no", "Y", "M", "N"),
            Shortcut("Show or hide HubSpot", "⇧H"),
        ]
    }

    private static let writing = [
        Shortcut("Send", "⌘⏎"), Shortcut("Bold", "⌘B"), Shortcut("Italic", "⌘I"), Shortcut("Underline", "⌘U"),
    ]

    private static let everywhere = [
        Shortcut("New message or event", "⌘N"), Shortcut("Quick add event", "⇧⌘N"), Shortcut("Event from message", "⇧⌘E"),
        Shortcut("Refresh", "⌘R"), Shortcut("Mail", "⌥⌘1"), Shortcut("Calendar", "⌥⌘2"), Shortcut("Switch mailbox", "⌘1 – ⌘9"),
        Shortcut("Settings", "⌘,"),
    ]

    private static let calendar = [
        Shortcut("Today", "T"), Shortcut("Day, week, month", "D", "W", "M"), Shortcut("Earlier", "←", "K"), Shortcut("Later", "→", "J"),
        Shortcut("Search events", "⌘F"), Shortcut("Edit event", "⏎"), Shortcut("Delete event", "⌫"), Shortcut("Undo", "⌘Z"),
        Shortcut("Answer yes, maybe, no", "Y", "M", "N"), Shortcut("Close event", "Esc"),
    ]

    private func group(_ title: String, _ shortcuts: [Shortcut]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(title)
                .font(Theme.Font.columnTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(shortcuts) { shortcut in
                    HStack(spacing: Theme.Space.xs) {
                        Text(shortcut.title)
                            .font(Theme.Font.small)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: Theme.Space.s)
                        ForEach(shortcut.keys, id: \.self) { KeyCap(text: $0) }
                    }
                    .padding(.horizontal, Theme.Space.m)
                    .frame(height: 26)
                    .overlay(alignment: .top) {
                        if shortcut.id != shortcuts.first?.id { Hairline().padding(.horizontal, Theme.Space.m) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.canvas))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        }
    }
}

private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, 5)
            .frame(minWidth: 20, minHeight: 18)
            .background(RoundedRectangle(cornerRadius: 5).fill(Theme.Palette.field))
            .fixedSize()
    }
}
