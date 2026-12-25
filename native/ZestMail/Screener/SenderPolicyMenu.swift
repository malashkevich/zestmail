import SwiftUI
import ZestCore
import ZestStore

/// What can be decided about the sender and the conversation of a message. Shared by the list row and the reader.
struct SenderPolicyMenu: View {
    let session: MailSession
    let row: MessageRow

    var body: some View {
        let sender = row.from.first, isMuted = session.isMuted(row)
        if isMuted || session.canMute(row) || session.senderKey(sender) != nil { Divider() }
        if isMuted {
            Button("Unmute Conversation") { session.unmute([row.id]) }
        } else if session.canMute(row) {
            Button("Mute Conversation") { session.mute([row.id]) }
        }
        if let key = session.senderKey(sender) {
            NotificationMenu(sessions: [session], keys: [key], domain: session.domainKey(sender))
            if let blocked = session.screening.policy.decisions(key.rawValue), blocked.value == .blocked {
                Button("Unblock \(blocked.key.title)") { session.unblock([blocked.key]) }
            } else {
                Button("Block Sender") { session.askToBlock([key]) }
                if let domain = session.domainKey(sender) { Button("Block Everyone at \(domain.title)") { session.askToBlock([domain]) } }
            }
        }
    }
}

/// The same for several chosen conversations.
struct SelectionPolicyMenu: View {
    let session: MailSession

    var body: some View {
        let blockable = session.blockableCount
        if session.canMuteSelected || blockable > 0 || session.hasBlockedSenders { Divider() }
        if session.canMuteSelected {
            Button(session.isSelectedMuted ? "Unmute Conversations" : "Mute Conversations") { session.toggleMuteSelected() }
        }
        if blockable > 0 { Button(blockable == 1 ? "Block Sender" : "Block Senders") { session.blockSelectedSenders() } }
        if session.hasBlockedSenders { Button("Unblock Senders") { session.unblockSelectedSenders() } }
    }
}

/// "Notifications": as the settings say, always or never, for a sender and for everybody at their domain.
struct NotificationMenu: View {
    /// A person is the same in all mailboxes.
    let sessions: [MailSession]
    let keys: [SenderKey]
    let domain: SenderKey?

    var body: some View {
        Menu("Notifications") {
            choices("From This Sender", keys)
            if let domain {
                Divider()
                Menu("From Everyone at \(domain.title)") { choices("From Everyone at \(domain.title)", [domain]) }
            }
        }
    }

    private func choices(_ title: String, _ keys: [SenderKey]) -> some View {
        Picker(title, selection: Binding {
            sessions.lazy.compactMap { session in keys.lazy.compactMap { session.screening.policy.rule($0)?.notification }.first }.first
        } set: { choice in
            for session in sessions { session.setNotification(choice, for: keys) }
        }) {
            Text(SenderNotification.title(nil)).tag(SenderNotification?.none)
            Text(SenderNotification.title(.always)).tag(SenderNotification?.some(.always))
            Text(SenderNotification.title(.never)).tag(SenderNotification?.some(.never))
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

extension SenderNotification {
    static func title(_ value: SenderNotification?) -> String {
        switch value {
        case nil: "As in Settings"
        case .always: "Always Notify"
        case .never: "Never Notify"
        }
    }
}

/// The same for a person in the address book, in every mailbox.
struct PersonPolicyMenu: View {
    let model: AppModel
    let emails: [String]
    var height: CGFloat = 30

    /// How many messages from them are in the Inboxes.
    @State private var count = 0
    @State private var isAsking = false

    private var keys: [SenderKey] { emails.compactMap { SenderKey(address: $0) } }

    var body: some View {
        let sessions = model.sessions
        if !sessions.isEmpty, !keys.isEmpty, sessions.allSatisfy({ session in keys.allSatisfy(session.canDecide) }) {
            Menu {
                NotificationMenu(sessions: sessions, keys: keys, domain: nil)
                Divider()
                if isBlocked { Button("Unblock") { unblock() } } else { Button("Block") { ask() } }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(SubtleButtonStyle(height: height))
            .fixedSize()
            .help("Notifications and blocking")
            .accessibilityLabel("Notifications and blocking")
            .alert("Block \(emails.count == 1 ? emails[0] : "\(emails.count) addresses")?", isPresented: $isAsking) {
                Button("Block and Move \(count)", role: .destructive) { block(cleaning: true) }
                Button("Only Block") { block(cleaning: false) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("There \(count == 1 ? "is 1 message" : "are \(count) messages") from them in Inbox. New mail will skip it.")
            }
        }
    }

    private var isBlocked: Bool {
        model.sessions.contains { session in keys.contains { session.screening.policy.rule($0)?.decision == .blocked } }
    }

    private func ask() {
        let keys = self.keys, sessions = model.sessions
        Task {
            var count = 0
            for session in sessions { count += (try? await session.store.inboxMessages(from: keys, account: session.accountID).fetch().count) ?? 0 }
            self.count = count
            if count > 0 { isAsking = true } else { block(cleaning: false) }
        }
    }

    private func block(cleaning: Bool) { for session in model.sessions { session.block(keys, cleaning: cleaning) } }

    private func unblock() {
        for session in model.sessions {
            let blocked = keys.filter { session.screening.policy.rule($0)?.decision == .blocked }
            if !blocked.isEmpty { session.unblock(blocked) }
        }
    }
}

/// The questions before a sender is blocked. One per window.
struct BlockAlert: ViewModifier {
    let session: MailSession

    func body(content: Content) -> some View {
        let screening = session.screening
        content.alert(title, isPresented: Binding { screening.question != nil } set: { if !$0 { screening.question = nil } },
                      presenting: screening.question) { question in
            switch question {
            case let .cleanUp(keys, count):
                Button("Block and Move \(count) to \(session.blockedPlaceTitle)", role: .destructive) { session.block(keys, cleaning: true) }
                Button("Only Block") { session.block(keys) }
            case let .unsubscribe(sender, _, byMessage):
                Button(byMessage ? "Send Message and Block" : "Send Request and Block") { session.confirmUnsubscribeAndBlock(sender) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { question in
            switch question {
            case let .cleanUp(_, count):
                Text("There \(count == 1 ? "is 1 message" : "are \(count) messages") from them in Inbox. New mail from them will go to "
                    + "\(session.blockedPlaceTitle) while \(Brand.name) is running.")
            case let .unsubscribe(_, destination, byMessage):
                Text(byMessage ? "To unsubscribe, a message will be sent to \(destination)."
                    : "The sender couldn’t be verified. The request to unsubscribe will be sent to \(destination).")
            }
        }
    }

    private var title: String {
        switch session.screening.question {
        case let .cleanUp(keys, _): keys.count == 1 ? "Block \(keys[0].title)?" : "Block \(keys.count) senders?"
        case let .unsubscribe(sender, _, _): "Unsubscribe and block \(sender.id)?"
        case nil: ""
        }
    }
}
