import SwiftUI
import ZestCore

/// The mailboxes: adding, signing out, the HubSpot connection of each.
struct AccountsSettingsView: View {
    let model: AppModel

    var body: some View {
        Form {
            ForEach(model.sessions) { AccountSection(model: model, session: $0) }
            Section {
                LabeledContent {
                    Button(model.sessions.isEmpty ? "Sign In…" : "Add Account…") {
                        // Adding goes on in the main window. Without mailboxes the sign-in screen is already there.
                        model.showMainWindow()
                        if !model.sessions.isEmpty { model.addAccount() }
                    }
                    .buttonStyle(SubtleButtonStyle())
                    .disabled(model.isAddingAccount)
                } label: {
                    Text(model.sessions.isEmpty ? "No accounts yet" : "Another account")
                    Text(model.providers)
                }
            }
        }
        .settingsForm(scrolls: model.sessions.count > 4)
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

    var body: some View {
        Section {
            HStack(spacing: Theme.Space.m) {
                SenderAvatar(address: EmailAddress(email: session.email), size: 34)
                VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                    Text(session.email)
                        .font(Theme.Font.columnTitle)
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
                    .buttonStyle(SubtleButtonStyle(tint: Theme.Palette.accentText))
                    .disabled(model.isAddingAccount)
                }
                Button("Sign Out…") { isLeaving = true }
                    .buttonStyle(SubtleButtonStyle())
            }
            .padding(.vertical, Theme.Space.xs)
            if let hubspot = session.hubspot { HubspotRow(hubspot: hubspot) }
        }
        .confirmationDialog("Sign out of \(session.name.text)?", isPresented: $isLeaving) {
            // Unsent mail brings up a warning of its own.
            Button("Sign Out", role: .destructive) { Task { await model.signOut(of: session) } }
        } message: {
            Text("Its mail and settings are removed from this Mac. The mail stays on the server.")
        }
    }

    private var state: (text: String, isProblem: Bool) {
        let provider = model.environment.providers.first { $0.kind == session.kind }?.shortName ?? session.kind
        if session.needsSignIn { return ("\(provider) · Sign in again to get new mail", true) }
        if session.status.connection == .offline { return ("\(provider) · No connection", true) }
        return (provider, false)
    }
}

private struct HubspotRow: View {
    let hubspot: HubspotModel

    var body: some View {
        LabeledContent {
            button
        } label: {
            HStack(spacing: Theme.Space.s) {
                HubspotMark(size: 15).foregroundStyle(Theme.Palette.hubspot)
                Text("HubSpot")
            }
            Text(detail)
                .foregroundStyle(hubspot.connectError == nil ? Theme.Palette.textSecondary : Theme.Palette.danger)
        }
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
            Button("Cancel") { hubspot.cancelConnecting() }.buttonStyle(SubtleButtonStyle())
        } else if let status = hubspot.status {
            HStack(spacing: Theme.Space.s) {
                if !status.isReady {
                    Button(status.isConnected ? "Reconnect…" : "Connect…") { hubspot.connect() }.buttonStyle(SubtleButtonStyle())
                }
                if status.isConnected {
                    Button("Disconnect") { Task { await hubspot.disconnect() } }.buttonStyle(SubtleButtonStyle())
                }
            }
        }
    }
}
