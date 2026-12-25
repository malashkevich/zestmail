import SwiftUI
import ZestCore
import ZestEngine
import ZestStore

/// The Screener and the decisions about senders, for one mailbox. On the page of Smart Inbox.
struct ScreeningSettings: View {
    let session: MailSession
    /// Signs in again, for the access that is missing.
    let grantAccess: () -> Void

    var body: some View {
        let policy = session.screening.policy
        let allowed = policy.rules.filter { $0.decision == .allowed }, blocked = policy.rules.filter { $0.decision == .blocked }
        SettingsSection("Screener", detail: "The mail stays in Inbox on the server and on your other devices. Turning this off shows all of it.") {
            SettingsToggle(title: "Screen new senders",
                           detail: "Whoever writes to you for the first time waits in Screener until you let them in. Those whose mail is already on "
                               + "this Mac, people you’ve written to, contacts and VIPs aren’t asked about.",
                           isOn: Binding { policy.isScreening } set: { session.setScreening($0) })
        }
        if !allowed.isEmpty {
            SettingsSection("Allowed Senders") {
                ForEach(allowed) { DecisionRow(session: session, rule: $0) }
            }
        }
        SettingsSection("Blocked Senders", detail: "This Mac moves their mail while \(Brand.name) is running. Until then other devices show it in Inbox.") {
            SettingsRow(title: "Move their mail to") {
                SettingsMenu("Move their mail to", selection: Binding { policy.blockedPlace } set: { session.setBlockedPlace($0) }, choices: [.trash, .junk]) {
                    $0 == .trash ? "Trash" : "Junk"
                }
            }
            if session.screening.blocksOnServer {
                SettingsToggle(title: "Block on the mail server too",
                               detail: "Works when this Mac is off. For addresses only: whole domains are blocked by this Mac.",
                               isOn: Binding { policy.blocksOnServer } set: { session.setBlocksOnServer($0) })
                if policy.blocksOnServer, let problem { problem }
            }
            AddSenderField(session: session, prompt: "name@example.com or example.com", button: "Block") { key in
                if policy.rule(key)?.decision == .blocked { return "\(key.title) is already blocked." }
                session.askToBlock([key])
                return nil
            }
            .id(session.id)
            ForEach(blocked) { DecisionRow(session: session, rule: $0) }
        }
    }

    private var problem: AnyView? {
        switch session.screening.filterProblem {
        case .accessNeeded:
            AnyView(SettingsRow(title: "\(session.name.text) is signed in without access to its filters",
                                detail: "Until you allow it, only this Mac blocks senders.") {
                Button("Grant Access…", action: grantAccess).settingsButton()
            })
        case .signInNeeded: AnyView(note("Sign in to \(session.name.text) again to block senders on the server."))
        case let .unavailable(reason), let .failed(reason): AnyView(note("Couldn’t block senders on the server. \(reason)"))
        case .offline: AnyView(note("Senders will be blocked on the server when you’re back online."))
        case nil: nil
        }
    }

    private func note(_ text: String) -> some View { SettingsNote(text).settingsRow() }
}

/// A sender or a domain with the decision about them.
private struct DecisionRow: View {
    let session: MailSession
    let rule: SenderRule

    var body: some View {
        SenderRuleRow(key: rule.key, note: rule.decision == .blocked && rule.isOnServer ? "Also on the server" : nil,
                      removeHelp: rule.decision == .blocked ? "Unblock" : "Ask again") {
            SettingsMenu("Decision", selection: Binding { rule.decision ?? .allowed } set: { decision in
                switch decision {
                case .allowed: session.allowSenders([rule.key])
                case .blocked: session.askToBlock([rule.key])
                }
            }, choices: [.allowed, .blocked]) { $0 == .allowed ? "Allowed" : "Blocked" }
        } remove: {
            if rule.decision == .blocked { session.unblock([rule.key]) } else { session.forgetDecision(about: [rule.key]) }
        }
    }
}

private struct SenderRuleRow<Control: View>: View {
    let key: SenderKey
    var note: String?
    let removeHelp: String
    @ViewBuilder let control: Control
    let remove: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            if key.isDomain {
                Image(systemName: "globe")
                    .font(Theme.Font.icon)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Theme.Palette.field))
                    .accessibilityLabel("Domain")
            } else {
                SenderAvatar(address: EmailAddress(email: key.rawValue), size: 26)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(key.title)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(key.title)
                if let note { Text(note).font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary) }
            }
            Spacer(minLength: Theme.Space.s)
            control
            PlainIconButton(systemImage: "xmark", help: "\(removeHelp): \(key.title)", tint: Theme.Palette.textTertiary, action: remove)
                .padding(.trailing, -6)
        }
        .frame(height: 46)
    }
}

/// Takes an address or a domain.
private struct AddSenderField: View {
    let session: MailSession
    let prompt: String
    let button: String
    /// Returns what is wrong, if anything.
    let add: (SenderKey) -> String?

    @State private var text = ""
    @State private var problem: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.s) {
                TextField("Address or domain", text: $text, prompt: Text(verbatim: prompt).foregroundStyle(Theme.Palette.textTertiary))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .focused($isFocused)
                    .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                    .frame(height: SettingsLayout.controlHeight)
                    .settingsField(isFocused: isFocused)
                    .onSubmit(submit)
                    .onChange(of: text) { problem = nil }
                    .accessibilityLabel("Address or domain")
                Button(button, action: submit)
                    .settingsButton()
                    .disabled(text.allSatisfy(\.isWhitespace))
            }
            if let problem { Text(problem).font(Theme.Font.small).foregroundStyle(Theme.Palette.danger).transition(.reveal) }
        }
        .motion(Motion.standard, value: problem)
        .settingsRow()
    }

    private func submit() {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        guard let key = Self.key(typed) else { return problem = "“\(typed)” isn’t an email address or a domain." }
        guard session.canDecide(about: key) else {
            return problem = key.isDomain && key.isPublicDomain ? "Anyone can have an address at \(key.title). Add the address instead."
                : "This is your own address or domain."
        }
        if let wrong = add(key) { return problem = wrong }
        text = ""
    }

    private static func key(_ text: String) -> SenderKey? {
        let address = EmailAddress(parsing: text)
        if address.isValid { return SenderKey(address: address.email) }
        let domain = text.hasPrefix("@") ? String(text.dropFirst()) : text
        return EmailAddress(email: "a@" + domain).isValid ? SenderKey(rawValue: "@" + domain) : nil
    }
}

/// Whose mail is announced in spite of the other settings. On the page of the notifications.
struct SenderNotificationSettings: View {
    let sessions: [MailSession]

    var body: some View {
        ForEach(sessions) { session in
            let rules = session.screening.policy.rules.filter { $0.notification != nil }
            SettingsSection("Notifications by Sender", detail: sessions.count > 1 ? "In \(session.name.text)" : nil) {
                AddSenderField(session: session, prompt: "name@example.com or example.com", button: "Add") { key in
                    if session.screening.policy.rule(key)?.notification != nil { return "\(key.title) is already in the list." }
                    session.setNotification(.always, for: [key])
                    return nil
                }
                ForEach(rules) { rule in
                    SenderRuleRow(key: rule.key, removeHelp: "As in Settings") {
                        SettingsMenu("Notifications", selection: Binding { rule.notification ?? .always } set: { session.setNotification($0, for: [rule.key]) },
                                     choices: [.always, .never]) { SenderNotification.title($0) }
                    } remove: {
                        session.setNotification(nil, for: [rule.key])
                    }
                }
            }
        }
    }
}
