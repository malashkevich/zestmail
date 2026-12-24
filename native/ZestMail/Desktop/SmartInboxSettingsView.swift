import SwiftUI
import ZestCore
import ZestStore

/// How each mailbox arranges its Inbox. The decisions are in the database, where the list takes them from.
struct SmartInboxSettingsView: View {
    let sessions: [MailSession]
    /// The mailbox to start with.
    let onScreen: MailSession.ID?

    @State private var mailbox: AccountID?

    var body: some View {
        if let session = sessions.chosen(mailbox ?? sessions.first { $0.id == onScreen }?.accountID) {
            Form {
                Section {
                    SettingsMailboxPicker(sessions: sessions, selection: Binding { session.accountID } set: { mailbox = $0 })
                    Picker(selection: Binding { session.messageList.inbox.mode } set: { session.setInboxMode($0) }) {
                        Text("Smart — Important, New & Seen").tag(InboxState.Mode.smart)
                        Text("New & Seen").tag(InboxState.Mode.newest)
                    } label: {
                        Text("Inbox sections")
                        Text("Important gathers unread mail that is flagged or from VIPs and people you’ve written to, and what you mark important yourself.")
                    }
                }
                Section {
                    AddVIPField(session: session)
                        .id(session.id)
                    if !vips(session).isEmpty {
                        SettingsAddressList(addresses: vips(session), removeHelp: "Remove from VIPs") {
                            session.setVIP(EmailAddress(email: $0), false)
                        }
                    }
                } header: {
                    Text("VIPs")
                    Text("Their mail is always important.")
                }
            }
            .settingsForm()
        } else {
            SettingsWithoutMailbox(systemImage: "sparkles", message: "Sign in to a mailbox to arrange its Inbox.")
        }
    }

    private func vips(_ session: MailSession) -> [String] { session.messageList.inbox.vips }
}

private struct AddVIPField: View {
    let session: MailSession

    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.s) {
                TextField("Add a VIP", text: $text, prompt: Text(verbatim: "name@example.com"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                    .onChange(of: text) { problem = nil }
                    .accessibilityLabel("Address of a new VIP")
                Button("Add", action: add)
                    .buttonStyle(SubtleButtonStyle())
                    .disabled(text.allSatisfy(\.isWhitespace))
            }
            if let problem {
                Text(problem).font(Theme.Font.small).foregroundStyle(Theme.Palette.danger)
            }
        }
    }

    private func add() {
        let address = EmailAddress(parsing: text)
        guard !address.email.isEmpty else { return }
        guard address.isValid else { return problem = "“\(address.email)” isn’t a valid email address." }
        guard !session.isOwn(address) else { return problem = "This is your own address." }
        guard !session.isVIP(address) else { return problem = "\(address.email) is already a VIP." }
        session.setVIP(address, true)
        text = ""
    }
}
