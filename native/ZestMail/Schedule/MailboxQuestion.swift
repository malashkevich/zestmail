import SwiftUI
import ZestCore
import ZestStore

/// What to ask about a folder or a label of the user.
enum MailboxQuestion: Equatable {
    case create(parent: MailboxID?, parentTitle: String?)
    case rename(MailboxID, title: String)
    case delete(MailboxID, title: String, hasChildren: Bool)
}

/// The dialogs of `MailSession.mailboxQuestion`. One per window.
struct MailboxQuestionAlert: ViewModifier {
    @Bindable var session: MailSession
    @State private var name = ""

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding { session.mailboxQuestion != nil } set: { if !$0 { session.mailboxQuestion = nil } },
                      presenting: session.mailboxQuestion) { question in
            switch question {
            case let .create(parent, _):
                TextField("Name", text: $name)
                Button("Create") { if !trimmed.isEmpty { session.createMailbox(named: trimmed, in: parent) } }
                Button("Cancel", role: .cancel) {}
            case let .rename(id, title):
                TextField("Name", text: $name)
                Button("Rename") { if !trimmed.isEmpty, trimmed != title { session.renameMailbox(id, to: trimmed) } }
                Button("Cancel", role: .cancel) {}
            case let .delete(id, _, _):
                Button("Delete", role: .destructive) { session.deleteMailbox(id) }
                Button("Cancel", role: .cancel) {}
            }
        } message: { question in
            if case let .delete(_, _, hasChildren) = question { Text(consequences(hasChildren)) }
        }
        .onChange(of: session.mailboxQuestion) { _, question in
            if case let .rename(_, title) = question { name = title } else if question != nil { name = "" }
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var title: String {
        switch session.mailboxQuestion {
        case .create(_, nil): "New \(session.mailboxWord)"
        case let .create(_, parent?): "New \(session.mailboxWord) in “\(parent)”"
        case let .rename(_, title): "Rename “\(title)”"
        case let .delete(_, title, _): "Delete “\(title)”?"
        case nil: ""
        }
    }

    /// What happens to the mail differs between servers.
    private func consequences(_ hasChildren: Bool) -> String {
        let isLabel = session.capabilities.containerKind == .labels
        let what = isLabel ? (hasChildren ? "The label and the labels inside it" : "The label") : (hasChildren ? "The folder and the folders inside it" : "The folder")
        if session.capabilities.keepsMailOfDeletedMailbox {
            return "\(what) will be deleted. The messages are kept: they stay in All Mail and everywhere else they are."
        }
        return "\(what) will be deleted from the mail server together with all the messages in \(hasChildren ? "them" : "it"). You can’t undo this."
    }
}
