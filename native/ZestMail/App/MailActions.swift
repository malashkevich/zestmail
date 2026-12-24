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
        guard session.capabilities.managesMailboxes, session.search.isActive || (session.place == nil && !session.isShowingScreener) else { return false }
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
