import SwiftUI
import ZestCore
import ZestStore

/// How each mailbox arranges its Inbox. The decisions are in the database, where the list takes them from.
struct SmartInboxSettingsView: View {
    let sessions: [MailSession]
    /// The mailbox to start with.
    let onScreen: MailSession.ID?
    let grantAccess: (MailSession) -> Void

    @State private var mailbox: AccountID?

    var body: some View {
        if let session = sessions.chosen(mailbox ?? sessions.first { $0.id == onScreen }?.accountID) {
            SettingsPage(.smartInbox) {
                SettingsSection {
                    SettingsMailboxRow(sessions: sessions, selection: Binding { session.accountID } set: { mailbox = $0 })
                    SettingsRow(title: "Inbox sections", detail: "Important gathers unread mail that is flagged or from VIPs and people "
                                + "you’ve written to, and what you mark important yourself.") {
                        SettingsMenu("Inbox sections", selection: Binding { session.messageList.inbox.mode } set: { session.setInboxMode($0) },
                                     choices: [.smart, .newest]) {
                            $0 == .smart ? "Smart — Important, New & Seen" : "New & Seen"
                        }
                    }
                }
                SplitSettings(session: session)
                    .id(session.id)
                SettingsSection("VIPs", detail: "Their mail is always important.") {
                    AddVIPField(session: session)
                        .id(session.id)
                    ForEach(session.messageList.inbox.vips, id: \.self) { address in
                        SettingsAddressRow(address: address, removeHelp: "Remove from VIPs") {
                            session.setVIP(EmailAddress(email: address), false)
                        }
                    }
                }
                ScreeningSettings(session: session) { grantAccess(session) }
            }
            // The rows the user adds and removes. Another mailbox is another page.
            .motion(Motion.layout, value: session.messageList.inbox.vips)
            .motion(Motion.layout, value: session.screening.policy.rules)
            .id(session.id)
        } else {
            SettingsPage(.smartInbox) { SettingsNote("Sign in to a mailbox to arrange its Inbox.") }
        }
    }
}

private struct AddVIPField: View {
    let session: MailSession

    @State private var text = ""
    @State private var problem: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.s) {
                TextField("Add a VIP", text: $text, prompt: Text(verbatim: "name@example.com").foregroundStyle(Theme.Palette.textTertiary))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .focused($isFocused)
                    .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                    .frame(height: SettingsLayout.controlHeight)
                    .settingsField(isFocused: isFocused)
                    .onSubmit(add)
                    .onChange(of: text) { problem = nil }
                    .accessibilityLabel("Address of a new VIP")
                Button("Add", action: add)
                    .settingsButton()
                    .disabled(text.allSatisfy(\.isWhitespace))
            }
            if let problem {
                Text(problem).font(Theme.Font.small).foregroundStyle(Theme.Palette.danger).transition(.reveal)
            }
        }
        .motion(Motion.standard, value: problem)
        .settingsRow()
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
