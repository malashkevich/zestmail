import SwiftUI
import ZestCore

struct ReadingSettingsView: View {
    @Bindable var preferences: PreferencesModel
    let sessions: [MailSession]

    var body: some View {
        Form {
            Section("Message List") {
                Picker(selection: $preferences.value.listDensity) {
                    Text("Comfortable").tag(AppPreferences.ListDensity.comfortable)
                    Text("Compact").tag(AppPreferences.ListDensity.compact)
                } label: {
                    Text("Density")
                    Text("Compact fits more messages by leaving out the preview.")
                }
                .pickerStyle(.segmented)
                Picker("Mark messages as read", selection: $preferences.value.markAsRead) {
                    Text("When opened").tag(AppPreferences.MarkAsRead.opened)
                    Text("After \(AppPreferences.markAsReadDelay.components.seconds) seconds").tag(AppPreferences.MarkAsRead.delayed)
                    Text("Only manually").tag(AppPreferences.MarkAsRead.manually)
                }
                Picker("After archiving or deleting, open", selection: $preferences.value.afterRemoval) {
                    Text("The message below").tag(AppPreferences.AfterRemoval.next)
                    Text("The message above").tag(AppPreferences.AfterRemoval.previous)
                    Text("Nothing").tag(AppPreferences.AfterRemoval.nothing)
                }
            }
            Section("Remote Images") {
                Picker(selection: $preferences.value.showsRemoteImages) {
                    Text("Ask before showing").tag(false)
                    Text("Always show").tag(true)
                } label: {
                    Text("Images in messages")
                    Text("Loading them can tell the sender when and where you read a message. In Junk they are never loaded without asking.")
                }
            }
            if trusting.isEmpty {
                Section("Always Show Images From") {
                    SettingsNote("No senders yet. To add one, choose “Always from Sender” above a message with hidden images.")
                }
            } else {
                ForEach(trusting) { session in
                    Section {
                        SettingsAddressList(addresses: session.remoteImages.senders, removeHelp: "Ask before showing images again") {
                            session.remoteImages.setTrusted($0, false)
                        }
                    } header: {
                        Text("Always Show Images From")
                        if sessions.count > 1 { Text("In \(session.name.text)") }
                    }
                }
            }
        }
        .settingsForm(scrolls: trusting.count > 2)
    }

    private var trusting: [MailSession] { sessions.filter { !$0.remoteImages.senders.isEmpty } }
}
