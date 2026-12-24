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
        SettingsPage(.shortcuts) {
            HStack(alignment: .top, spacing: SettingsLayout.contentPadding) {
                VStack(spacing: SettingsLayout.sectionSpacing) {
                    group("Mail", mail)
                    group("Writing", writing)
                }
                VStack(spacing: SettingsLayout.sectionSpacing) {
                    group("Everywhere", Self.everywhere)
                    group("Calendar", Self.calendar)
                }
            }
        }
    }

    private var mail: [Shortcut] {
        let isSender = preferences.value.replyKey == .sender
        return [
            Shortcut("Next message", "↓", "J"), Shortcut("Previous message", "↑", "K"),
            Shortcut("Reply", isSender ? "R" : "A"), Shortcut("Reply all", isSender ? "A" : "R"), Shortcut("Forward", "F"),
            Shortcut("New message", "C"), Shortcut("Archive", "E"), Shortcut("Move to Trash", "⌫", "#"),
            Shortcut("Snooze, or remind if no reply", "H"), Shortcut("Spam or not spam", "!"), Shortcut("Move to…", "V"), Shortcut("Labels", "L"),
            Shortcut("Flag", "S"), Shortcut("Mark as read or unread", "U"), Shortcut("Search", "/"),
            Shortcut("Undo archive, snooze, move, label", "⌘Z"),
            Shortcut("Close message or search", "Esc"), Shortcut("Answer yes, maybe, no", "Y", "M", "N"),
            Shortcut("Show or hide HubSpot", "⇧H"),
        ]
    }

    private var writing: [Shortcut] {
        let archives = preferences.value.sendsAndArchives
        return [
            Shortcut("Send", archives ? "⇧⌘⏎" : "⌘⏎"), Shortcut("Send and archive", archives ? "⌘⏎" : "⇧⌘⏎"),
            Shortcut("Bold", "⌘B"), Shortcut("Italic", "⌘I"), Shortcut("Underline", "⌘U"),
        ]
    }

    private static let everywhere = [
        Shortcut("New message or event", "⌘N"), Shortcut("Quick add event", "⇧⌘N"), Shortcut("Event from message", "⇧⌘E"),
        Shortcut("Refresh", "⌘R"), Shortcut("Mail", "⌥⌘1"), Shortcut("Calendar", "⌥⌘2"), Shortcut("Contacts", "⌥⌘3"),
        Shortcut("Switch mailbox", "⌘1 – ⌘9"),
        Shortcut("Settings", "⌘,"),
    ]

    private static let calendar = [
        Shortcut("Today", "T"), Shortcut("Day, week, month", "D", "W", "M"), Shortcut("Earlier", "←", "K"), Shortcut("Later", "→", "J"),
        Shortcut("Search events", "⌘F"), Shortcut("Edit event", "⏎"), Shortcut("Delete event", "⌫"), Shortcut("Undo", "⌘Z"),
        Shortcut("Answer yes, maybe, no", "Y", "M", "N"), Shortcut("Close event", "Esc"),
    ]

    private func group(_ title: String, _ shortcuts: [Shortcut]) -> some View {
        SettingsSection(title) {
            ForEach(shortcuts) { shortcut in
                HStack(spacing: Theme.Space.xs) {
                    Text(shortcut.title)
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: Theme.Space.s)
                    ForEach(shortcut.keys, id: \.self) { KeyCap(text: $0) }
                }
                .frame(height: 38)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 22)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(Theme.Palette.listBackground))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
            .fixedSize()
    }
}
