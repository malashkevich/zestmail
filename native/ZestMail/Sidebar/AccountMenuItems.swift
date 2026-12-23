import SwiftUI

/// "Account" in the menu bar and the menu of the account at the top of the sidebar. The menu bar also lists the
/// mailboxes; in the sidebar they have rows of their own.
struct AccountMenuItems: View {
    let model: AppModel
    /// ⌘1…⌘9 belong to the menu bar: it works when the window is closed too, and a key must have one owner.
    var isMenuBar = false

    var body: some View {
        if isMenuBar {
            ForEach(Array(model.sessions.enumerated()), id: \.element.id) { index, session in
                Toggle(isOn: Binding { session === model.session } set: { _ in choose(session) }) {
                    Text(title(session))
                }
                .badge(model.unread(in: session))
                .keyboardShortcut(index < 9 ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)"))) : nil)
            }
            if !model.sessions.isEmpty { Divider() }
        }
        Button("Add Account…") {
            if isMenuBar { model.showMainWindow() }
            model.addAccount()
        }
        // The sign-in screen offers the same.
        .disabled(model.sessions.isEmpty || model.isAddingAccount)
        if let session = model.session { AccountActions(model: model, session: session, isMenuBar: isMenuBar) }
    }

    private func title(_ session: MailSession) -> String {
        session.needsSignIn ? "\(session.name.text) — sign in again" : session.name.text
    }

    private func choose(_ session: MailSession) {
        model.showMainWindow()
        model.show(session)
    }
}

/// What can be done with one mailbox, not necessarily the one on the screen.
struct AccountActions: View {
    let model: AppModel
    let session: MailSession
    var isMenuBar = false

    var body: some View {
        if session.needsSignIn {
            Button("Sign In Again…") {
                if isMenuBar { model.showMainWindow() }
                model.signInAgain(to: session)
            }
            .disabled(model.isAddingAccount)
        }
        if let hubspot = session.hubspot, hubspot.canConnect {
            Button("Connect HubSpot…") {
                if isMenuBar { model.showMainWindow() }
                // Connecting goes on in the panel of that mailbox.
                model.show(session)
                hubspot.connectFromMenu()
            }
        }
        Divider()
        Button("Sign Out of \(session.name.text)") { Task { await model.signOut(of: session) } }
    }
}

/// The menu of the account at the top of the sidebar, drawn by the app: the system menu is translucent, and over
/// the dark rail its items are hard to read.
struct AccountPopover: View {
    let model: AppModel
    @Binding var isOpen: Bool

    struct Entry: Identifiable {
        let title: String
        var isDisabled = false
        let action: () -> Void
        var id: String { title }
    }

    /// The same actions as `AccountMenuItems` offers in the sidebar, in groups; a hairline goes between the groups.
    static func groups(model: AppModel) -> [[Entry]] {
        var actions = [Entry(title: "Add Account…", isDisabled: model.sessions.isEmpty || model.isAddingAccount) { model.addAccount() }]
        guard let session = model.session else { return [actions] }
        if session.needsSignIn {
            actions.append(Entry(title: "Sign In Again…", isDisabled: model.isAddingAccount) { model.signInAgain(to: session) })
        }
        if let hubspot = session.hubspot, hubspot.canConnect {
            actions.append(Entry(title: "Connect HubSpot…") { hubspot.connectFromMenu() })
        }
        return [actions, [Entry(title: "Sign Out of \(session.name.text)") { Task { await model.signOut(of: session) } }]]
    }

    var body: some View {
        let groups = Self.groups(model: model)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                if index > 0 {
                    Rectangle()
                        .fill(Theme.Palette.hairline)
                        .frame(height: 1)
                        .padding(.horizontal, Theme.Space.s)
                        .padding(.vertical, Theme.Space.xs)
                }
                ForEach(group) { entry in
                    AccountPopoverRow(entry: entry) {
                        isOpen = false
                        entry.action()
                    }
                }
            }
        }
        .padding(5)
        .frame(minWidth: 220)
        .fixedSize()
        // The fill is larger than the content so that the arrow is opaque too.
        .background(Theme.Palette.control.padding(-80))
    }
}

private struct AccountPopoverRow: View {
    let entry: AccountPopover.Entry
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(entry.title)
                .font(Theme.Font.body)
                .foregroundStyle(entry.isDisabled ? Theme.Palette.textTertiary : Theme.Palette.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, Theme.Space.s)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.small)
                    .fill(isHovered && !entry.isDisabled ? Theme.Palette.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(entry.isDisabled)
        .onHover { isHovered = $0 }
    }
}
