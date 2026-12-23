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
