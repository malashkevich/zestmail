import SwiftUI
import ZestCore

/// The keys the app knows, for reference. Those of commands come from `CommandRegistry`; the rest, listed here, only move
/// around or belong to the calendar and to a message being written.
struct ShortcutsSettingsView: View {
    let preferences: PreferencesModel

    private struct Shortcut: Identifiable {
        let title: String
        /// Any of these.
        let keys: [String]
        var id: String { title }

        init(_ title: String, _ keys: String...) { self.init(title, keys: keys) }
        init(_ title: String, keys: [String]) { self.title = title; self.keys = keys }
    }

    var body: some View {
        SettingsPage(.shortcuts) {
            HStack(alignment: .top, spacing: SettingsLayout.contentPadding) {
                VStack(spacing: SettingsLayout.sectionSpacing) {
                    group("Mail", mail)
                    group("Writing", writing)
                }
                VStack(spacing: SettingsLayout.sectionSpacing) {
                    group("Everywhere", everywhere)
                    group("Calendar", Self.calendar)
                }
            }
        }
    }

    private var mail: [Shortcut] {
        [Shortcut("Next message", "↓", "J"), Shortcut("Previous message", "↑", "K"), Shortcut("Select several", "⇧↓", "⇧↑", "⇧ click"),
         Shortcut("Add to selection", "X", "⌘ click")]
            + commands([.writing, .message, .list], except: ["list.select", "message.deletePermanently", "list.clearSelection", "list.clearSearch"])
            + [Shortcut("Close message, search or selection", "Esc"), Shortcut("Answer yes, maybe, no", "Y", "M", "N")]
    }

    private var everywhere: [Shortcut] {
        commands([.app, .go]) + [Shortcut("Switch mailbox", "⌘1 – ⌘9"), Shortcut("Settings", "⌘,")]
    }

    private func commands(_ sections: Set<AppCommand.Section>, except hidden: Set<String> = []) -> [Shortcut] {
        CommandRegistry.all.filter { sections.contains($0.section) && !hidden.contains($0.id) }
            .map { Shortcut($0.title.replacingOccurrences(of: "…", with: ""), keys: $0.keys(preferences.value)) }
            .filter { !$0.keys.isEmpty }
    }

    private var writing: [Shortcut] {
        let archives = preferences.value.sendsAndArchives
        return [
            Shortcut("Send", archives ? "⇧⌘⏎" : "⌘⏎"), Shortcut("Send and archive", archives ? "⌘⏎" : "⇧⌘⏎"),
            Shortcut("Bold", "⌘B"), Shortcut("Italic", "⌘I"), Shortcut("Underline", "⌘U"),
        ]
    }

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
