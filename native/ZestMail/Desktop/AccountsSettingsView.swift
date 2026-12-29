import SwiftUI
import ZestCore
import ZestHubspot

/// The mailboxes: adding, signing out, the owner's name, the HubSpot connection of each.
struct AccountsSettingsView: View {
    let model: AppModel

    /// The column of the avatars, and of the mark under each.
    fileprivate static let iconSize: CGFloat = 36

    var body: some View {
        SettingsPage(.accounts) {
            ForEach(model.sessions) { AccountSection(model: model, session: $0) }
            SettingsSection("Add an Account") {
                SettingsRow(title: model.sessions.isEmpty ? "No accounts yet" : "Another mailbox", detail: model.providers) {
                    Button(model.sessions.isEmpty ? "Sign In…" : "Add Account…") {
                        // Adding goes on in the main window. Without mailboxes the sign-in screen is already there.
                        model.showMainWindow()
                        if !model.sessions.isEmpty { model.addAccount() }
                    }
                    .settingsButton()
                    .disabled(model.isAddingAccount)
                }
            }
        }
    }
}

private extension AppModel {
    /// What can be added, in the words of the providers.
    var providers: String { environment.providers.map { $0.detail ?? $0.title }.joined(separator: " · ") }
}

private struct AccountSection: View {
    let model: AppModel
    let session: MailSession

    @State private var isLeaving = false
    @State private var isRenaming = false

    var body: some View {
        SettingsSection {
            HStack(spacing: Theme.Space.m) {
                AccountAvatar(session: session, size: AccountsSettingsView.iconSize)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.email)
                        .font(Theme.Font.settingsHeading)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(session.email)
                    Text(state.text)
                        .font(Theme.Font.small)
                        .foregroundStyle(state.isProblem ? Theme.Palette.flagText : Theme.Palette.textSecondary)
                }
                Spacer(minLength: Theme.Space.s)
                if session.needsSignIn {
                    Button("Sign In Again…") {
                        model.showMainWindow()
                        model.signInAgain(to: session)
                    }
                    .settingsButton(tint: Theme.Palette.accentText)
                    .disabled(model.isAddingAccount)
                }
                Button("Sign Out…") { isLeaving = true }
                    .settingsButton(tint: Theme.Palette.danger)
            }
            .settingsRow(hasDetail: true)
            Group {
                if isRenaming {
                    AccountNameEditor(senders: session.senders) { rename(false) }
                } else {
                    let name = session.senders.settings.accountName
                    SettingsRow(title: "Name", detail: name ?? "Not set. Mail goes out with the address only.") {
                        Button(name == nil ? "Set Name…" : "Change…") { rename(true) }
                            .settingsButton()
                            .accessibilityLabel("Change the name of \(session.email)")
                    }
                }
            }
            // In line with the address, and with the title of the HubSpot row.
            .padding(.leading, AccountsSettingsView.iconSize + Theme.Space.m)
            if let hubspot = session.hubspot {
                HubspotRow(hubspot: hubspot)
                if hubspot.status?.isConnected == true { HiddenDomains(hubspot: hubspot) }
            }
        }
        .confirmationDialog("Sign out of \(session.name.text)?", isPresented: $isLeaving) {
            // Unsent mail brings up a warning of its own.
            Button("Sign Out", role: .destructive) { Task { await model.signOut(of: session) } }
        } message: {
            Text("Its mail and settings are removed from this Mac. The mail stays on the server.")
        }
    }

    private func rename(_ isRenaming: Bool) { withMotion(Motion.standard) { self.isRenaming = isRenaming } }

    private var state: (text: String, isProblem: Bool) {
        let provider = model.environment.providers.first { $0.kind == session.kind }?.shortName ?? session.kind
        if session.needsSignIn { return ("\(provider) · Sign in again to get new mail", true) }
        if session.status.connection == .offline { return ("\(provider) · No connection", true) }
        return (provider, false)
    }
}

/// The name in From. Cleared, it is the server's again.
private struct AccountNameEditor: View {
    let senders: SendersModel
    let close: () -> Void

    @State private var name: String
    @FocusState private var isFocused: Bool

    init(senders: SendersModel, close: @escaping () -> Void) {
        self.senders = senders
        self.close = close
        _name = State(initialValue: senders.settings.accountName ?? "")
    }

    var body: some View {
        let serverName = senders.settings.serverName
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                TextField("Name", text: $name, prompt: Text(verbatim: serverName ?? "Name").foregroundStyle(Theme.Palette.textTertiary))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .focused($isFocused)
                    .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                    .frame(height: SettingsLayout.controlHeight)
                    .settingsField(isFocused: isFocused)
                    .onSubmit(save)
                    .accessibilityLabel("Name in From")
                Button("Cancel", action: close).settingsButton()
                Button("Save", action: save).settingsButton()
            }
            SettingsNote(serverName.map { "People see it in the mail you send. Leave it empty to use “\($0)”, the name from the server." }
                         ?? "People see it in the mail you send. Without a name they see only the address.")
        }
        .settingsRow()
        .onAppear { isFocused = true }
    }

    private func save() {
        senders.setAccountName(name)
        close()
    }
}

private struct HubspotRow: View {
    let hubspot: HubspotModel

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            HubspotMark(size: 17)
                .foregroundStyle(Theme.Palette.hubspot)
                .frame(width: AccountsSettingsView.iconSize)
            SettingsRowLabel(title: "HubSpot", detail: detail,
                             detailColor: hubspot.connectError == nil ? Theme.Palette.textSecondary : Theme.Palette.danger)
            Spacer(minLength: Theme.Space.s)
            button
        }
        .settingsRow(hasDetail: true)
    }

    private var detail: String {
        if hubspot.isConnecting { return "Continue in your browser…" }
        if let error = hubspot.connectError { return error }
        guard let status = hubspot.status else { return "Checking the connection…" }
        guard status.isConnected else { return "Shows the people in a message and logs it to their records." }
        if status.needsReconnect { return "HubSpot needs to be connected again." }
        let account = status.hubDomain ?? status.portalID.map { "Account \($0)" }
        return ["Connected", account, status.user].compactMap(\.self).joined(separator: " · ")
    }

    @ViewBuilder private var button: some View {
        if hubspot.isConnecting {
            Button("Cancel") { hubspot.cancelConnecting() }.settingsButton()
        } else if let status = hubspot.status {
            HStack(spacing: Theme.Space.s) {
                if !status.isReady {
                    Button(status.isConnected ? "Reconnect…" : "Connect…") { hubspot.connect() }.settingsButton()
                }
                if status.isConnected {
                    Button("Disconnect") { Task { await hubspot.disconnect() } }.settingsButton()
                }
            }
        }
    }
}

/// The domains HubSpot is not shown for: the user's own company and whatever they add.
private struct HiddenDomains: View {
    let hubspot: HubspotModel

    @State private var text = ""
    @State private var problem: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SettingsRowLabel(title: "Don’t show HubSpot for", detail: "Mail with only people on these domains has no HubSpot panel. "
                             + "In other mail they are left out of it.")
            HStack(spacing: Theme.Space.s) {
                TextField("Add a domain", text: $text, prompt: Text(verbatim: "example.com").foregroundStyle(Theme.Palette.textTertiary))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .focused($isFocused)
                    .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                    .frame(height: SettingsLayout.controlHeight)
                    .settingsField(isFocused: isFocused)
                    .onSubmit(add)
                    .onChange(of: text) { problem = nil }
                    .accessibilityLabel("Domain to hide HubSpot for")
                Button("Add", action: add)
                    .settingsButton()
                    .disabled(text.allSatisfy(\.isWhitespace))
            }
            if let problem {
                Text(problem).font(Theme.Font.small).foregroundStyle(Theme.Palette.danger).transition(.reveal)
            }
            VStack(spacing: 0) {
                ForEach(hubspot.hiddenDomains, id: \.self) { domain in
                    HStack(spacing: Theme.Space.s) {
                        Text(domain).font(Theme.Font.body).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: Theme.Space.s)
                        PlainIconButton(systemImage: "xmark", help: "Show HubSpot for \(domain)", tint: Theme.Palette.textTertiary) {
                            hubspot.setHiddenDomains(hubspot.hiddenDomains.filter { $0 != domain })
                        }
                        .padding(.trailing, -6)
                    }
                    .frame(height: 32)
                }
            }
        }
        // In line with the title of the HubSpot row.
        .padding(.leading, AccountsSettingsView.iconSize + Theme.Space.m)
        .motion(Motion.standard, value: problem)
        .motion(Motion.layout, value: hubspot.hiddenDomains)
        .settingsRow(hasDetail: true)
    }

    private func add() {
        guard !text.allSatisfy(\.isWhitespace) else { return }
        guard let domain = OwnDomains.normalized(text) else { return problem = "Enter a domain, such as example.com." }
        guard !hubspot.hiddenDomains.contains(domain) else { return problem = "\(domain) is already in the list." }
        hubspot.setHiddenDomains((hubspot.hiddenDomains + [domain]).sorted())
        text = ""
    }
}
