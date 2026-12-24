import SwiftUI
import ZestCore
import ZestEngine
import ZestStore

/// Which actions make sense for messages that are in one place: in the list on the screen, or open in the reader.
@MainActor
struct RowActions {
    let session: MailSession
    /// Where the messages are. nil: in the user's label or folder, or, in a search over all mail, in different ones.
    let role: MailboxRole?

    /// For the rows of the list on the screen.
    init(session: MailSession) {
        self.session = session
        role = session.search.isActive ? session.search.scope.role : session.selectedMailboxRole
    }

    /// For the open message: a search or a list of a label can lead to one that is in Trash.
    init(session: MailSession, header: ReaderModel.Header) {
        self.session = session
        let roles = Set(header.mailboxIDs.compactMap { session.sidebar.node(for: $0)?.role })
        role = roles.contains(.trash) ? .trash : roles.contains(.junk) ? .junk : RowActions(session: session).role
    }

    private func exists(_ role: MailboxRole) -> Bool { session.sidebar.roleNodes.contains { $0.role == role } }

    var canArchive: Bool {
        switch role {
        case .archive, .trash, .junk, .drafts: false
        case .inbox, .sent, .flagged, .all, nil: true
        }
    }

    var canTrash: Bool { role != .trash }

    /// A server without a Junk folder has nowhere to put spam.
    var canMarkJunk: Bool {
        switch role {
        case .junk, .trash, .sent, .drafts: false
        case .inbox, .archive, .flagged, .all, nil: exists(.junk)
        }
    }

    var isJunk: Bool { role == .junk }

    /// Out of Junk ("not spam") and out of Trash.
    var canRestore: Bool { role == .junk || role == .trash }

    /// Received mail that is not thrown away.
    var canSnooze: Bool {
        guard session.capabilities.managesMailboxes, session.place == nil || session.search.isActive else { return false }
        return switch role {
        case .inbox, .archive, .all, .flagged, nil: true
        case .sent, .drafts, .junk, .trash: false
        }
    }

    var canMove: Bool { role != .drafts }

    var canLabel: Bool {
        guard session.capabilities.customLabels else { return false }
        return role != .trash && role != .junk && role != .drafts
    }

    var canDeletePermanently: Bool { role == .trash && session.capabilities.deletesPermanently }
}

/// An action that can be taken back.
struct UndoableAction {
    /// For the menu: "Undo Archive".
    var title: String
    var undo: MailUndo
}

/// The banner at the bottom of the window after an action on messages.
struct ActionToast: View {
    struct State: Equatable {
        /// The same text twice in a row is still a new banner.
        var id: Int
        var text: String
        var canUndo: Bool
    }
    let state: State
    let undo: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            if state.canUndo {
                Text(state.text).lineLimit(1)
                Button("Undo", action: undo)
                    .buttonStyle(.plain)
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.Palette.zest)
                    .help(ActionHint.text("Undo", key: "⌘Z"))
            } else {
                Label(state.text, systemImage: "checkmark").lineLimit(1)
            }
        }
        .toastFrame()
    }
}

/// What to ask before messages are deleted for good.
enum DeletionQuestion: Equatable {
    /// Everything in Trash or Junk.
    case empty(MailboxID, title: String)
    /// These conversations.
    case messages([MessageID], conversations: Int)

    var title: String {
        switch self {
        case let .empty(_, title): "Delete everything in \(title)?"
        case let .messages(_, count): count == 1 ? "Delete this conversation permanently?" : "Delete \(count) conversations permanently?"
        }
    }

    var button: String {
        switch self {
        case let .empty(_, title): "Empty \(title)"
        case .messages: "Delete"
        }
    }
}

/// The confirmation of permanent deletion. One per window.
struct DeletionAlert: ViewModifier {
    @Bindable var session: MailSession

    func body(content: Content) -> some View {
        content.alert(session.deletionQuestion?.title ?? "",
                      isPresented: Binding { session.deletionQuestion != nil } set: { if !$0 { session.deletionQuestion = nil } },
                      presenting: session.deletionQuestion) { question in
            Button(question.button, role: .destructive) { session.confirmDeletion(question) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The messages will be deleted from the mail server too. You can’t undo this.")
        }
    }
}

/// "Message" in the menu bar: what can be done with the open conversation. The keys are plain letters that the window
/// handles itself (`MailSession.handleKey`). As key equivalents of the menu they would also take the letters away from
/// text being typed, so the menu only shows them.
struct MessageMenuItems: View {
    let model: AppModel

    var body: some View {
        // In the calendar no message is on the screen.
        let session = model.section == .mail ? model.session : nil
        let actions = session?.openActions
        let row = session?.selectedRow
        item("Archive", key: "E", isEnabled: actions?.canArchive) { $0.archiveSelected() }
        if actions?.canDeletePermanently == true {
            item("Delete Permanently…", key: "⌫", isEnabled: true) { $0.trashSelected() }
        } else {
            item("Move to Trash", key: "⌫", isEnabled: actions?.canTrash) { $0.trashSelected() }
        }
        if actions?.role == .trash {
            item("Move to Inbox", isEnabled: true) { $0.restoreSelected() }
        } else {
            item(actions?.isJunk == true ? "Not Spam" : "Mark as Spam", key: "!",
                 isEnabled: actions.map { $0.canMarkJunk || $0.isJunk }) { $0.toggleJunkSelected() }
        }
        Divider()
        item(row?.isRead == false ? "Mark as Read" : "Mark as Unread", key: "U", isEnabled: row != nil) { $0.toggleReadSelected() }
        item(row?.isFlagged == true ? "Remove Flag" : "Flag", key: "S", isEnabled: row != nil) { $0.toggleFlaggedSelected() }
        Divider()
        if session?.canSnoozeSelected != true, session?.canRemindSelected == true {
            item("Remind If No Reply…", key: "H", isEnabled: true) { $0.pickLaterForSelected() }
        } else {
            item("Snooze…", key: "H", isEnabled: session?.canSnoozeSelected) { $0.pickLaterForSelected() }
        }
        item("Move to…", key: "V", isEnabled: actions?.canMove) { $0.pickMailboxForSelected(.move) }
        if session?.capabilities.customLabels == true {
            item("Labels…", key: "L", isEnabled: actions?.canLabel) { $0.pickMailboxForSelected(.labels) }
        }
        Divider()
        item(session?.lastUndoTitle.map { "Undo \($0)" } ?? "Undo", key: "⌘Z", isEnabled: session?.lastUndoTitle != nil) { $0.undoLastAction() }
        if let session, let node = session.selectedMailboxID.flatMap(session.sidebar.node(for:)), session.canEmpty(node) {
            item("Empty \(node.title)…", isEnabled: true) { $0.askToEmpty(node) }
        }
    }

    private func item(_ title: String, key: String? = nil, isEnabled: Bool?, action: @escaping (MailSession) -> Void) -> some View {
        Button(title) {
            guard model.section == .mail, let session = model.session else { return }
            model.showMainWindow()
            action(session)
        }
        .badge(key.map { Text($0) })
        .disabled(isEnabled != true)
    }
}
