import Foundation
import ZestCore
import ZestSmartInbox
import ZestStore

// The sections of a Smart inbox: marking one as read, and moving mail between them by hand.
extension MailSession {
    // MARK: - All of a section as read

    /// Seen has nothing to mark, and New is the whole of a Classic inbox: there is "Mark All as Read" for it.
    static let markableSections: [InboxGroup] = [.important, .people, .notifications, .newsletters]

    func canMarkRead(_ kind: InboxGroup) -> Bool {
        !search.isActive && messageList.isSmart && Self.markableSections.contains(kind)
            && messageList.section(kind)?.rows.contains { !$0.isRead } == true
    }

    /// Everything the section shows, also when it is collapsed. What has come back by a reminder stays until it is opened.
    func markRead(_ kind: InboxGroup) {
        guard canMarkRead(kind), let mailbox = selectedMailboxID, let section = messageList.section(kind) else { return }
        // From the database: a message may have come to one of the conversations a moment ago.
        let keys = section.rows.filter { !$0.isRead }.map(messageList.key(of:))
        let unread = ((try? store.messages(ofConversations: keys, in: mailbox).fetchNow()) ?? []).filter { !$0.isRead }
        guard !unread.isEmpty else { return }
        perform(.setRead(unread.map(\.id), true), undoTitle: "Mark \(kind.title) as Read", done: phrase(keys.count, "in \(kind.title) marked as read"))
    }

    // MARK: - The category

    /// nil gives the decision back to the rules.
    func setCategory(_ category: InboxCategory?, of ids: [MessageID]) {
        let conversations = ids.compactMap(messageList.conversation(of:))
        guard !conversations.isEmpty else { return }
        if let category { messageList.reveal([InboxGroup(category)]) }
        // What was moved must not stay in Important.
        let raised = category == nil ? [] : conversations.filter { messageList.isInImportant($0.messages[0].id) }.map(\.messages[0].id)
        let messages = conversations.map { $0.messages.map(\.id) }
        savePreference { store in
            for ids in messages { try await store.setCategory(category, ofConversation: ids) }
            for id in raised { try await store.setImportance(false, of: id) }
        }
    }

    /// The same for all mail of the sender, what is here and what is to come. nil gives it back to the rules.
    /// - Parameter id: the message the user is looking at: its own decision would hide the one about the sender.
    func setCategory(_ category: InboxCategory?, ofSender address: EmailAddress, from id: MessageID) {
        if let category { messageList.reveal([InboxGroup(category)]) }
        let account = accountID, messages = messageList.conversation(of: id)?.messages.map(\.id) ?? []
        savePreference { store in
            try await store.setCategory(category, ofSender: address.email, account: account)
            try await store.setCategory(nil, ofConversation: messages)
        }
    }

    func category(ofSender address: EmailAddress) -> InboxCategory? { messageList.inbox.senderCategories[address.email.trimmed.lowercased()] }

    /// Conversations of a Smart inbox that a command is about.
    var canCategorizeSelected: Bool { !search.isActive && messageList.isSmart && hasTarget }

    func setCategoryOfSelected(_ category: InboxCategory) {
        guard canCategorizeSelected else { return }
        setCategory(category, of: hasSelection ? pickedRows.map(\.id) : selectedMessageID.map { [$0] } ?? [])
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
