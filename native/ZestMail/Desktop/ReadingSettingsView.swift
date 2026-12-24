import SwiftUI
import ZestCore

struct ReadingSettingsView: View {
    @Bindable var preferences: PreferencesModel
    let sessions: [MailSession]

    var body: some View {
        SettingsPage(.reading) {
            SettingsSection("Message List") {
                SettingsRow(title: "Density", detail: "Compact fits more messages by leaving out the preview.") {
                    SettingsSegments(title: "Density", selection: $preferences.value.listDensity, choices: [.comfortable, .compact]) {
                        $0 == .compact ? "Compact" : "Comfortable"
                    }
                }
                SettingsRow(title: "Mark messages as read") {
                    SettingsMenu("Mark messages as read", selection: $preferences.value.markAsRead, choices: [.opened, .delayed, .manually]) {
                        switch $0 {
                        case .opened: "When opened"
                        case .delayed: "After \(AppPreferences.markAsReadDelay.components.seconds) seconds"
                        case .manually: "Only manually"
                        }
                    }
                }
                SettingsRow(title: "After archiving or deleting, open") {
                    SettingsMenu("After archiving or deleting, open", selection: $preferences.value.afterRemoval, choices: [.next, .previous, .nothing]) {
                        switch $0 {
                        case .next: "The message below"
                        case .previous: "The message above"
                        case .nothing: "Nothing"
                        }
                    }
                }
            }
            SettingsSection("Remote Images") {
                SettingsRow(title: "Images in messages",
                            detail: "Loading them can tell the sender when and where you read a message. In Junk they are never loaded without asking.") {
                    SettingsMenu("Images in messages", selection: $preferences.value.showsRemoteImages, choices: [false, true]) {
                        $0 ? "Always show" : "Ask before showing"
                    }
                }
            }
            if trusting.isEmpty {
                SettingsSection("Always Show Images From") {
                    SettingsNote("No senders yet. To add one, choose “Always from Sender” above a message with hidden images.")
                }
            }
            ForEach(trusting) { session in
                SettingsSection("Always Show Images From", detail: sessions.count > 1 ? "In \(session.name.text)" : nil) {
                    ForEach(session.remoteImages.senders, id: \.self) { sender in
                        SettingsAddressRow(address: sender, removeHelp: "Ask before showing images again") {
                            session.remoteImages.setTrusted(sender, false)
                        }
                    }
                }
            }
        }
    }

    private var trusting: [MailSession] { sessions.filter { !$0.remoteImages.senders.isEmpty } }
}
