import SwiftUI
import ZestCore
import ZestStore

struct ComposingSettingsView: View {
    @Bindable var preferences: PreferencesModel
    let sessions: [MailSession]
    let contacts: ContactsModel?

    @State private var mailbox: AccountID?

    var body: some View {
        SettingsPage(.composing) {
            SettingsSection("Sending") {
                SettingsRow(title: "Undo Send", detail: "How long a message waits before it goes out.") {
                    SettingsMenu("Undo Send", selection: $preferences.value.undoSendDelay, choices: AppPreferences.undoSendDelays) { "\($0) seconds" }
                }
                SettingsRow(title: "The R key", detail: "The A key does the other one.") {
                    SettingsMenu("The R key", selection: $preferences.value.replyKey, choices: [.sender, .everyone]) {
                        $0 == .sender ? "Reply" : "Reply All"
                    }
                }
                SettingsToggle(title: "Archive after replying", detail: preferences.value.sendsAndArchives
                                   ? "⌘⏎ sends a reply and archives the conversation. ⇧⌘⏎ only sends."
                                   : "⌘⏎ only sends a reply. ⇧⌘⏎ sends and archives the conversation.",
                               isOn: $preferences.value.sendsAndArchives)
            }
            if let session = sessions.chosen(mailbox) {
                let isOnServer = contacts?.serverSenders[session.accountID]
                SettingsSection("Addresses", detail: note(isOnServer)) {
                    SettingsMailboxRow(sessions: sessions, selection: Binding { session.accountID } set: { mailbox = $0 })
                    SenderSettingsRows(session: session, isOnServer: isOnServer)
                        .id(session.id)
                }
                SettingsSection("Signatures", detail: "Added to new messages. In a message you can change it, choose another one or remove it.") {
                    SignatureSettingsRows(session: session)
                        .id(session.id)
                    SettingsToggle(title: "Add to replies and forwards", isOn: $preferences.value.signsReplies)
                }
            }
        }
    }

    private func note(_ isOnServer: Bool?) -> String {
        switch isOnServer {
        case true?: "A reply goes out from the address the message came to. The addresses, their names and the default one are set up in the mailbox on the web."
        case false?: "A reply goes out from the address the message came to. A new message goes out from the default one."
        case nil: "Sign in again to change the addresses."
        }
    }
}
