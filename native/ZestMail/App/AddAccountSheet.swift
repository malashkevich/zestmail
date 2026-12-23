import SwiftUI

/// Adding a mailbox, or signing in to one again, over the main window. The mailboxes behind it go on working.
struct AddAccountSheet: View {
    let model: AppModel

    var body: some View {
        let signIn = model.signIn
        VStack(alignment: .leading, spacing: 0) {
            Text(signIn.expectedEmail == nil ? "Add Account" : "Sign In Again")
                .font(Theme.Font.columnTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(signIn.expectedEmail.map { "\($0) needs you to sign in again. Its mail stays on this Mac." }
                ?? "Each account keeps its own mail, search and notifications.")
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Theme.Space.xs)

            AccountSignInSteps(signIn: signIn, cancel: nil)
                .frame(maxWidth: .infinity, minHeight: 96)
                .padding(.vertical, Theme.Space.m)

            HStack(spacing: Theme.Space.s) {
                Spacer()
                Button("Cancel") { model.cancelAddingAccount() }
                    .buttonStyle(SubtleButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 380)
        .background(Theme.Palette.card)
    }
}

/// Choosing a provider, waiting for it, an error. The same in the sheet and on the dark sign-in screen: the colors
/// follow the color scheme.
struct AccountSignInSteps: View {
    let signIn: AccountSignIn
    /// Stops the attempt. nil: the container has a button for it.
    let cancel: (() -> Void)?

    var body: some View {
        VStack(spacing: Theme.Space.m) {
            if let provider = signIn.provider {
                if let problem = provider.presentation.setupProblem {
                    SetupProblemView(message: problem)
                    if signIn.providers.count > 1 { back }
                } else {
                    switch provider.signIn {
                    case .browser: browser(provider)
                    case .credentials: if let form = signIn.form { PasswordSignInFields(signIn: signIn, form: form) }
                    }
                }
            } else {
                choice
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var choice: some View {
        if let only = signIn.providers.first, signIn.providers.count == 1 {
            if let problem = only.presentation.setupProblem {
                SetupProblemView(message: problem)
            } else {
                Button { signIn.choose(only) } label: {
                    Text(only.presentation.buttonTitle).frame(minWidth: 220)
                }
                .buttonStyle(ZestButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
        } else {
            VStack(spacing: Theme.Space.s) {
                ForEach(signIn.providers) { provider in
                    ProviderButton(provider: provider) { signIn.choose(provider) }
                }
            }
        }
    }

    /// The browser is open, or it did not work out.
    @ViewBuilder private func browser(_ provider: AccountProvider) -> some View {
        if signIn.isWorking {
            ProgressView().controlSize(.small)
            Text(provider.presentation.progressMessage)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
            if let cancel {
                Button("Cancel", action: cancel)
                    .buttonStyle(.plain)
                    .font(Theme.Font.smallMedium)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .keyboardShortcut(.cancelAction)
            }
        } else {
            Button { signIn.retry() } label: {
                Text(provider.presentation.buttonTitle).frame(minWidth: 220)
            }
            .buttonStyle(ZestButtonStyle())
            .keyboardShortcut(.defaultAction)
            SignInErrorText(error: signIn.error, link: signIn.helpLink)
            if signIn.providers.count > 1, signIn.expectedEmail == nil { back }
        }
    }

    private var back: some View { OtherAccountsButton(signIn: signIn) }
}

/// Back to the list of providers.
struct OtherAccountsButton: View {
    let signIn: AccountSignIn

    var body: some View {
        Button("Other Accounts") { signIn.reset() }
            .buttonStyle(.plain)
            .font(Theme.Font.smallMedium)
            .foregroundStyle(Theme.Palette.accentText)
    }
}

/// Why the last attempt failed.
struct SignInErrorText: View {
    let error: String?
    var link: ErrorText.HelpLink?

    var body: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.danger)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                // The error text must be copyable: it can contain a link from the server.
                .textSelection(.enabled)
            if let link { HelpLinkView(link: link) }
        }
    }
}

struct HelpLinkView: View {
    let link: ErrorText.HelpLink

    var body: some View {
        Link(destination: link.url) {
            HStack(spacing: Theme.Space.xs) {
                Text(link.title)
                Image(systemName: "arrow.up.right").font(Theme.Font.smallIcon)
            }
        }
        .font(Theme.Font.smallMedium)
        .foregroundStyle(Theme.Palette.accentText)
        .help(link.url.absoluteString)
    }
}

private struct ProviderButton: View {
    let provider: AccountProvider
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.m) {
                Image(systemName: provider.systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.Palette.accent)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(provider.title)
                        .font(Theme.Font.bodyMedium)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    if let detail = provider.detail {
                        Text(detail)
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(.horizontal, Theme.Space.m)
            .frame(height: 46)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.large)
                .fill(isHovered ? Theme.Palette.hover : .clear))
            .background(RoundedRectangle(cornerRadius: Theme.Radius.large)
                .fill(Theme.Palette.control))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large)
                .strokeBorder(isHovered ? Theme.Palette.hairlineStrong : Theme.Palette.hairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct SetupProblemView: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.s) {
            Image(systemName: "wrench.and.screwdriver")
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.textSecondary)
                .padding(.top, 2)
            Text(message)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Space.m)
        .frame(maxWidth: 440, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.large).fill(Theme.Palette.field))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large)
            .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
    }
}
