import SwiftUI
import ZestCore
import ZestStore

struct ComposingSettingsView: View {
    @Bindable var preferences: PreferencesModel
    let sessions: [MailSession]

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
            }
            if let session = sessions.chosen(mailbox) {
                SettingsSection("Signature", detail: "Plain text, added to new messages. In a message you can change or remove it.") {
                    SettingsMailboxRow(sessions: sessions, selection: Binding { session.accountID } set: { mailbox = $0 })
                    SignatureField(session: session)
                        .id(session.id)
                    SettingsToggle(title: "Add to replies and forwards", isOn: $preferences.value.signsReplies)
                }
            }
        }
    }
}

private struct SignatureField: View {
    @Bindable var session: MailSession
    @FocusState private var isFocused: Bool

    var body: some View {
        TextEditor(text: $session.signature)
            .font(Theme.Font.body)
            .foregroundStyle(Theme.Palette.textPrimary)
            .scrollContentBackground(.hidden)
            .focused($isFocused)
            .padding(.horizontal, Theme.Space.s)
            .padding(.vertical, Theme.Space.m)
            .frame(height: 116)
            .settingsField(isFocused: isFocused)
            .overlay(alignment: .topLeading) {
                if session.signature.isEmpty {
                    Text("No signature")
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        // The text view insets its text by 5.
                        .padding(.horizontal, Theme.Space.s + 5)
                        .padding(.vertical, Theme.Space.m)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("Signature of \(session.name.text)")
            .padding(.top, Theme.Space.m)
            .padding(.bottom, Theme.Space.l)
    }
}
