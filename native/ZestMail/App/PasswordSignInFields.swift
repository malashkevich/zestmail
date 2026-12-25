import SwiftUI
import ZestImap

/// The form of a mailbox that opens with a password: the address and the password first, the servers only if they
/// were not found or the user wants to see them.
struct PasswordSignInFields: View {
    let signIn: AccountSignIn
    @Bindable var form: PasswordSignInForm

    private enum Field: Hashable { case email, password, imapHost, imapPort, smtpHost, smtpPort, username }
    @FocusState private var focus: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            VStack(spacing: Theme.Space.s) {
                input("Email", text: $form.email, prompt: "name@example.com", field: .email)
                    .textContentType(.username)
                    .disabled(form.isAgain)
                    .onSubmit(proceed)
                if form.acceptsPasswords {
                    input("Password", text: $form.password, prompt: "Password", field: .password, isSecure: true)
                        .textContentType(.password)
                        .onSubmit(proceed)
                }
            }
            if let problem = form.emailProblem { note(problem, systemImage: "exclamationmark.triangle", tint: Theme.Palette.danger) }
            servers
            if let hint = form.hint { hintView(hint) }
            if let error = signIn.error {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    note(error, systemImage: "exclamationmark.triangle", tint: Theme.Palette.danger, color: Theme.Palette.danger)
                        .textSelection(.enabled)
                    if let link = signIn.helpLink { HelpLinkView(link: link).padding(.leading, 20) }
                }
            }
        }
        .disabled(signIn.isWorking)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { focus = form.isAgain ? .password : .email }
        .onChange(of: focus) { old, new in
            if old == .email, new != .email { form.emailEntered() }
        }
        .onChange(of: form.email) { signIn.dismissError() }

        if form.acceptsPasswords { button }
        if signIn.isWorking {
            Button("Stop") { signIn.stop() }
                .buttonStyle(TextButtonStyle(text: Theme.Palette.textSecondary))
                .font(Theme.Font.smallMedium)
        } else if signIn.providers.count > 1, !form.isAgain {
            OtherAccountsButton(signIn: signIn)
        }
    }

    // MARK: - The button

    private var button: some View {
        Button(action: proceed) {
            HStack(spacing: Theme.Space.s) {
                if signIn.isWorking { ProgressView().controlSize(.small) }
                Text(signIn.isWorking ? signIn.provider?.presentation.progressMessage ?? ""
                     : form.lookup == .idle ? "Continue" : signIn.provider?.presentation.buttonTitle ?? "")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(ZestButtonStyle())
        .keyboardShortcut(.defaultAction)
        .disabled(!isButtonEnabled)
        .opacity(isButtonEnabled || signIn.isWorking ? 1 : 0.5)
    }

    private var isButtonEnabled: Bool { !signIn.isWorking && (form.lookup == .idle || form.canSignIn) }

    /// Return in any field and the button: the next step that is possible.
    private func proceed() {
        guard !signIn.isWorking else { return }
        if form.canSignIn {
            signIn.run { [form] in try await form.signIn() }
        } else if form.lookup == .idle {
            form.proceed()
            if form.emailProblem == nil { focus = .password }
        } else if form.isSettled, form.acceptsPasswords, form.password.isEmpty {
            focus = .password
        }
    }

    // MARK: - Servers

    @ViewBuilder private var servers: some View {
        switch form.lookup {
        case .idle:
            EmptyView()
        case .searching:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Looking up the mail servers…")
            }
            .font(Theme.Font.small)
            .foregroundStyle(Theme.Palette.textSecondary)
        case .found, .notFound:
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if form.lookup == .notFound {
                    note("The mail servers weren’t found. Enter them as your provider describes.", systemImage: "info.circle")
                } else {
                    if !form.showsServers {
                        Text(form.summary)
                            .font(Theme.Font.small)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    disclosure
                }
                if form.showsServers { serverFields.transition(.reveal) }
            }
        }
    }

    private var disclosure: some View {
        Button { withMotion(Motion.standard) { form.showsServers.toggle() } } label: {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "chevron.right")
                    .font(Theme.Font.smallIcon)
                    .rotationEffect(.degrees(form.showsServers ? 90 : 0))
                Text(form.showsServers ? "Server settings" : "Edit server settings")
            }
            .font(Theme.Font.smallMedium)
        }
        .buttonStyle(TextButtonStyle(text: Theme.Palette.textSecondary))
    }

    private var serverFields: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            server("Incoming mail (IMAP)", host: $form.servers.imapHost, prompt: "imap.example.com", port: $form.servers.imapPort,
                   security: $form.servers.imapSecurity, ports: [.tls: "993", .startTLS: "143"], fields: (.imapHost, .imapPort))
            server("Outgoing mail (SMTP)", host: $form.servers.smtpHost, prompt: "smtp.example.com", port: $form.servers.smtpPort,
                   security: $form.servers.smtpSecurity, ports: [.tls: "465", .startTLS: "587"], fields: (.smtpHost, .smtpPort))
            caption("User name")
            input("User name", text: $form.servers.username, prompt: form.email.isEmpty ? "Same as the email address" : form.email, field: .username)
                .onSubmit(proceed)
        }
    }

    /// The usual port follows the security option and the other way round; an unusual one is left alone.
    @ViewBuilder private func server(_ title: String, host: Binding<String>, prompt: String, port: Binding<String>, security: Binding<ImapSecurity>,
                                     ports: [ImapSecurity: String], fields: (host: Field, port: Field)) -> some View {
        caption(title)
        HStack(spacing: 6) {
            input("\(title), server", text: host, prompt: prompt, field: fields.host).onSubmit(proceed)
            input("\(title), port", text: Binding { port.wrappedValue } set: { value in
                let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(5))
                guard digits != port.wrappedValue else { return }
                port.wrappedValue = digits
                if let usual = ports.first(where: { $0.value == digits })?.key { security.wrappedValue = usual }
            }, prompt: "Port", field: fields.port)
                .onSubmit(proceed)
                .frame(width: 56)
            Picker("\(title), security", selection: Binding { security.wrappedValue } set: { value in
                if port.wrappedValue == ports[security.wrappedValue], let usual = ports[value] { port.wrappedValue = usual }
                security.wrappedValue = value
            }) {
                Text("SSL/TLS").tag(ImapSecurity.tls)
                Text("STARTTLS").tag(ImapSecurity.startTLS)
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 96)
        }
    }

    // MARK: - The provider

    @ViewBuilder private func hintView(_ hint: ImapProviderHint) -> some View {
        if !hint.acceptsPasswords {
            note("\(hint.note ?? "\(hint.name) doesn’t accept passwords from mail apps.") This account can’t be connected.",
                 systemImage: "exclamationmark.triangle", tint: Theme.Palette.flag)
        } else if let url = hint.appPasswordURL, signIn.helpLink == nil {
            // Once a password is rejected, the error says the same.
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                note("\(hint.name) needs an app password instead of your usual one.", systemImage: "key")
                HelpLinkView(link: .appPassword(url)).padding(.leading, 20)
            }
        }
        if hint.acceptsPasswords, let text = hint.note { note(text, systemImage: "info.circle") }
    }

    // MARK: - Pieces

    private func caption(_ text: String) -> some View {
        Text(text).font(Theme.Font.caption).foregroundStyle(Theme.Palette.textSecondary)
    }

    private func note(_ text: String, systemImage: String, tint: Color = Theme.Palette.textSecondary,
                      color: Color = Theme.Palette.textPrimary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemImage).font(Theme.Font.smallIcon).foregroundStyle(tint).frame(width: 14)
            Text(text)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Theme.Font.small)
    }

    private func input(_ label: String, text: Binding<String>, prompt: String, field: Field, isSecure: Bool = false) -> some View {
        let prompt = Text(prompt).foregroundStyle(Theme.Palette.textTertiary)
        return Group {
            if isSecure {
                SecureField(label, text: text, prompt: prompt)
            } else {
                TextField(label, text: text, prompt: prompt).autocorrectionDisabled()
            }
        }
        .labelsHidden()
        .textFieldStyle(.plain)
        .font(Theme.Font.body)
        .foregroundStyle(Theme.Palette.textPrimary)
        .focused($focus, equals: field)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.field))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
            .strokeBorder(focus == field ? Theme.Palette.accent : .clear, lineWidth: 1.5)
            .motion(Motion.quick, value: focus == field))
    }
}
