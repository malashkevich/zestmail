import SwiftUI
import ZestCore
import ZestStore

struct ComposingSettingsView: View {
    @Bindable var preferences: PreferencesModel
    let sessions: [MailSession]

    @State private var mailbox: AccountID?

    var body: some View {
        Form {
            Section("Sending") {
                Picker(selection: $preferences.value.undoSendDelay) {
                    ForEach(AppPreferences.undoSendDelays, id: \.self) { Text("\($0) seconds").tag($0) }
                } label: {
                    Text("Undo Send")
                    Text("How long a message waits before it goes out.")
                }
                Picker(selection: $preferences.value.replyKey) {
                    Text("Reply").tag(AppPreferences.Reply.sender)
                    Text("Reply All").tag(AppPreferences.Reply.everyone)
                } label: {
                    Text("The R key")
                    Text("The A key does the other one.")
                }
            }
            if let session = sessions.chosen(mailbox) {
                Section("Signature") {
                    SettingsMailboxPicker(sessions: sessions, selection: Binding { session.accountID } set: { mailbox = $0 })
                    SignatureField(session: session)
                        .id(session.id)
                    Toggle("Add to replies and forwards", isOn: $preferences.value.signsReplies)
                }
            }
        }
        .settingsForm()
    }
}

private struct SignatureField: View {
    @Bindable var session: MailSession
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            TextEditor(text: $session.signature)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .padding(.horizontal, Theme.Space.xs)
                .padding(.vertical, Theme.Space.s)
                .frame(height: 104)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.canvas))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                    .strokeBorder(isFocused ? Theme.Palette.accent : Theme.Palette.hairlineStrong, lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    if session.signature.isEmpty {
                        Text("No signature")
                            .font(Theme.Font.body)
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .padding(.horizontal, Theme.Space.xs + 5)
                            .padding(.vertical, Theme.Space.s)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("Signature of \(session.name.text)")
            SettingsNote("Plain text, added to messages from \(session.name.text). In a message you can change or remove it.")
        }
    }
}
