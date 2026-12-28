import AppKit
import ZestCore
import ZestEngine
import ZestStore
import Foundation

// Several conversations chosen in the list, and actions on all of them at once.
//
// While something is chosen, no message is open: the reader shows what is chosen, and nothing is marked read on the
// way. Every action on a selection is one `MailIntent`, so it is one step to undo.
extension MailSession {
    /// The messages of an action.
    struct Targets {
        /// All messages of the conversations.
        var messages: [MessageID]
        /// nil: a single row, the action finds the rest of its conversation itself.
        var conversations: Int?
    }

    /// What the marks of the chosen rows are, or of the open one. Rows that the list has not loaded are not counted.
    struct Marks {
        var hasUnread = false, hasRead = false, hasFlagged = false, hasUnflagged = false

        mutating func add(_ row: MessageRow) {
            if row.isRead { hasRead = true } else { hasUnread = true }
            if row.isFlagged { hasFlagged = true } else { hasUnflagged = true }
        }
    }

    var hasSelection: Bool { !selection.isEmpty }

    /// Rows can be chosen in mailboxes and in search results. The Screener and the lists of what is planned have buttons in
    /// every row instead.
    var canSelectRows: Bool { (search.isActive || selectedMailboxID != nil) && !displayOrder.isEmpty }

    /// Something to act on.
    var hasTarget: Bool { hasSelection || selectedMessageID != nil }

    /// What the row of this message is remembered by. A search finds messages, a mailbox shows conversations.
    func key(of id: MessageID) -> ConversationKey {
        search.isActive ? .message(id) : messageList.conversation(of: id)?.id ?? .message(id)
    }

    func isPicked(_ id: MessageID) -> Bool { hasSelection && selection.contains(key(of: id)) }

    /// The keyboard is on this row while others are being chosen.
    func hasCursor(_ id: MessageID) -> Bool { hasSelection && selection.focus == key(of: id) }

    /// The row where the keyboard is, if it is on the screen.
    var cursorID: MessageID? { selection.focus.flatMap(listed)?.id }

    /// A row is a conversation, not a message.
    private var groupsByThread: Bool { !search.isActive && messageList.groupsByThread }

    private var displayKeys: [ConversationKey] { displayOrder.map(key(of:)) }

    /// The row on the screen, with the marks of the whole conversation.
    private func listed(_ key: ConversationKey) -> MessageRow? {
        guard search.isActive else { return messageList.conversation(for: key)?.row }
        if case let .message(id) = key { return search.row(for: id) }
        return nil
    }

    /// The chosen rows that the list has, from top to bottom.
    var pickedRows: [MessageRow] {
        guard hasSelection else { return [] }
        return displayOrder.filter { selection.contains(key(of: $0)) }.compactMap { listed(key(of: $0)) }
    }

    var marks: Marks {
        var marks = Marks()
        if hasSelection {
            for key in selection.ids { if let row = listed(key) { marks.add(row) } }
        } else if let row = selectedRow {
            marks.add(row)
        }
        return marks
    }

    // MARK: - Choosing

    /// A click with ⌘ or ⇧.
    /// - Returns: false for a plain click.
    func selectWithClick(_ id: MessageID) -> Bool {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        if modifiers.contains(.shift) { extendSelection(to: id) } else if modifiers.contains(.command) { toggleSelection(id) } else { return false }
        return true
    }

    /// ⌘-click. The open conversation is the first one chosen.
    func toggleSelection(_ id: MessageID) {
        guard canSelectRows else { return }
        if !hasSelection, let open = selectedMessageID { selection.toggle(key(of: open)) }
        selection.toggle(key(of: id))
        selectionWasMade()
    }

    /// X: the conversation where the keyboard is.
    func toggleSelectionAtCursor() {
        guard canSelectRows else { return }
        let order = displayKeys
        guard let key = (hasSelection ? nil : selectedMessageID.map(key(of:))) ?? selection.focus.flatMap({ order.contains($0) ? $0 : nil })
                ?? order.first else { return }
        selection.toggle(key)
        selectionWasMade()
    }

    /// ⇧-click.
    func extendSelection(to id: MessageID) {
        guard canSelectRows else { return }
        startFromOpenMessage()
        selection.extend(to: key(of: id), in: displayKeys)
        selectionWasMade()
    }

    /// ⇧↑ and ⇧↓.
    func extendSelection(by offset: Int) {
        guard canSelectRows else { return }
        let order = displayKeys
        startFromOpenMessage()
        selection.extend(by: offset, in: order)
        selectionWasMade()
        loadMoreIfNeeded(at: selection.focus, in: order)
    }

    private func startFromOpenMessage() {
        if !hasSelection, let open = selectedMessageID { selection.reset(to: key(of: open)) }
    }

    /// J and K: with a selection only the keyboard moves, otherwise the neighbour opens.
    func moveCursor(_ offset: Int) {
        guard hasSelection else { return selectAdjacentMessage(offset) }
        let order = displayKeys
        selection.moveFocus(by: offset, in: order)
        loadMoreIfNeeded(at: selection.focus, in: order)
    }

    private func loadMoreIfNeeded(at key: ConversationKey?, in order: [ConversationKey]) {
        if let key, key == order.last, !search.isActive, messageList.loadsMoreByItself { messageList.loadMore() }
    }

    /// ⌘A: every row on the screen. Rows of folded sections are not there.
    func selectAllRows() {
        guard canSelectRows else { return }
        let order = displayKeys
        selection.select(order)
        selectionWasMade()
        guard !search.isActive, let mailbox = selectedMailboxID else { return }
        let query = store.conversationKeys(in: mailbox, among: shownTab?.messages, byThread: messageList.groupsByThread), place = messageList.place
        Task {
            guard let all = try? await query.fetch(), hasSelection, !search.isActive, messageList.place == place else { return }
            // A conversation that is in Inbox only because nobody has replied has no messages there.
            let known = Set(all)
            everything = order.filter { !known.contains($0) } + all
        }
    }

    /// What "select all" could still add. nil: the selection is not all rows of the list, or there is nothing more.
    var selectAllOffer: Int? {
        guard let everything, hasSelection, everything.count > selection.count, !search.isActive,
              displayOrder.allSatisfy({ selection.contains(key(of: $0)) }) else { return nil }
        return everything.count
    }

    /// Also what the list has not been scrolled to, as far as it is on this Mac.
    func selectEverything() {
        guard let everything else { return }
        selection.select(everything)
        selectionWasMade()
    }

    /// Esc. The keyboard stays where it was.
    func clearSelection() {
        selection.clear()
        everything = nil
    }

    func resetSelection(to key: ConversationKey? = nil) {
        selection.reset(to: key)
        everything = nil
    }

    private func selectionWasMade() {
        if hasSelection { selectedMessageID = nil } else { everything = nil; selectedMessageID = nil }
    }

    // MARK: - The list changes

    /// Rows that are gone leave the selection. Those pushed out of the loaded part by new mail do not.
    /// - Parameter returned: those of the old ones that did not stand by their date.
    func listChanged(from old: [ListConversation], returned: Set<ConversationKey> = []) {
        guard !search.isActive, hasSelection || selection.focus != nil else { return }
        let list = messageList
        let end = list.isCutOff ? list.rows.last?.date : nil
        let known = old.filter { conversation in returned.contains(conversation.id) || end.map { conversation.messages[0].date > $0 } ?? true }
        var changed = selection
        changed.listChanged(from: Set(known.map(\.id)), to: Set(list.conversations.map(\.id))) { key in
            // The message has become part of a conversation.
            if case let .message(id) = key { list.conversation(of: id)?.id } else { nil }
        }
        // Every row on the screen asks about the selection, and most changes of the list do not touch it.
        if changed != selection { selection = changed }
        if !hasSelection { everything = nil }
    }

    func searchChanged(from old: [SearchHit]) {
        guard search.isActive, hasSelection || selection.focus != nil else { return }
        func keys(_ hits: [SearchHit]) -> Set<ConversationKey> { Set(hits.flatMap { [$0.row] + $0.others }.map { .message($0.id) }) }
        selection.listChanged(from: keys(old), to: keys(search.results))
    }

    /// These messages are about to leave the list.
    /// - Returns: false if nothing was chosen.
    func leaveSelection(with ids: [MessageID]) -> Bool {
        guard hasSelection else { return false }
        let leaving = Set(ids.map(key(of:))), order = displayKeys
        if order.contains(where: { selection.contains($0) && !leaving.contains($0) }) {
            selection.listChanged(from: leaving, to: [])
        } else {
            // Everything chosen goes. The next step down leads to what comes after it.
            let first = order.firstIndex(where: leaving.contains) ?? 0
            resetSelection(to: order[..<first].last)
        }
        return true
    }

    // MARK: - Actions

    /// What an action on this row is about: the selection if the row is in it.
    func targets(of id: MessageID) -> Targets { isPicked(id) ? pickedTargets : Targets(messages: [id]) }

    /// The selection, or else the open conversation.
    var selectedTargets: Targets? { hasSelection ? pickedTargets : selectedMessageID.map { Targets(messages: [$0]) } }

    private var pickedTargets: Targets {
        let messages = pickedMessages()
        return Targets(messages: messages.map(\.id), conversations: Self.conversationCount(messages, byThread: groupsByThread))
    }

    /// From the database in one query: the list may not have been scrolled to all of them.
    private func pickedMessages() -> [MessageMarks] {
        let keys = Array(selection.ids)
        if search.isActive {
            return (try? store.marks(ofMessages: keys.compactMap { if case let .message(id) = $0 { id } else { nil } }).fetchNow()) ?? []
        }
        guard let mailbox = selectedMailboxID else { return [] }
        let found = (try? store.messages(ofConversations: keys, in: mailbox).fetchNow()) ?? []
        guard messageList.isInbox else { return found }
        // The sent message nobody has replied to is on the screen, but not in Inbox.
        let ids = Set(found.map(\.id))
        let returned = keys.flatMap { messageList.conversation(for: $0)?.messages ?? [] }.filter { !ids.contains($0.id) && schedule.isOnlyReminder($0) }
        return found + returned.map { MessageMarks(id: $0.id, threadID: $0.threadID, isRead: $0.isRead, isFlagged: $0.isFlagged) }
    }

    private static func conversationCount(_ messages: [MessageMarks], byThread: Bool) -> Int {
        !byThread ? messages.count : Set(messages.map { $0.threadID.map(ConversationKey.thread) ?? .message($0.id) }).count
    }

    /// Marks the chosen conversations. Unread is set on the newest message of each.
    func setReadPicked(_ isRead: Bool) {
        let messages = pickedMessages()
        let changed = isRead ? messages.filter { !$0.isRead } : newest(messages) { $0.allSatisfy(\.isRead) }
        guard !changed.isEmpty else { return }
        let what = isRead ? "read" : "unread"
        perform(.setRead(changed.map(\.id), isRead), undoTitle: "Mark as \(what.capitalized)",
                done: phrase(Self.conversationCount(changed, byThread: groupsByThread), "marked as \(what)"))
    }

    /// As in a single row: a flag goes on the newest message, removing it clears the whole conversation.
    func setFlaggedPicked(_ isFlagged: Bool) {
        let messages = pickedMessages()
        let changed = isFlagged ? newest(messages) { !$0.contains(where: \.isFlagged) } : messages.filter(\.isFlagged)
        guard !changed.isEmpty else { return }
        perform(.setFlagged(changed.map(\.id), isFlagged), undoTitle: isFlagged ? "Flag" : "Remove Flag",
                done: phrase(Self.conversationCount(changed, byThread: groupsByThread), isFlagged ? "flagged" : "no longer flagged"))
    }

    /// The newest message of every conversation that satisfies the condition.
    private func newest(_ messages: [MessageMarks], where condition: ([MessageMarks]) -> Bool) -> [MessageMarks] {
        guard groupsByThread else { return messages.filter { condition([$0]) } }
        var order: [ConversationKey] = [], groups: [ConversationKey: [MessageMarks]] = [:]
        for message in messages {
            let key = message.threadID.map(ConversationKey.thread) ?? .message(message.id)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(message)
        }
        return order.compactMap { groups[$0] }.filter(condition).map { $0[0] }
    }

    /// The newest message of each chosen conversation, or the open message: whom an action on senders is about.
    var selectedNewest: [MessageID] {
        hasSelection ? newest(pickedMessages()) { _ in true }.map(\.id) : selectedMessageID.map { [$0] } ?? []
    }

    // MARK: - All as read

    var canMarkAllRead: Bool {
        if search.isActive { return search.results.contains { !$0.row.isRead || $0.others.contains { !$0.isRead } } }
        if let shownTab { return !shownTab.unread.isEmpty || messageList.rows.contains { !$0.isRead } }
        return (selectedMailboxID.flatMap(sidebar.node(for:))?.unreadCount ?? 0) > 0 || messageList.rows.contains { !$0.isRead }
    }

    /// Everything the search has found, the tab of Inbox, or the whole mailbox as far as it is on this Mac.
    func markAllRead() {
        let ids: [MessageID]
        var left = 0
        if search.isActive {
            ids = search.results.flatMap { [$0.row] + $0.others }.filter { !$0.isRead }.map(\.id)
        } else {
            guard let mailbox = selectedMailboxID else { return }
            guard shownTab == nil else { return markTabRead(in: mailbox) }
            ids = (try? store.unreadMessageIDs(in: mailbox).fetchNow()) ?? []
            left = max(0, (sidebar.node(for: mailbox)?.unreadCount ?? 0) - ids.count)
        }
        let rest = "\(left) older unread \(left == 1 ? "message isn’t" : "messages aren’t") on this Mac yet"
        guard !ids.isEmpty else { return showNotice(left > 0 ? "Nothing to mark: \(rest)." : "There are no unread messages here.") }
        perform(.setRead(ids, true), undoTitle: "Mark All as Read",
                done: "\(ids.count) \(ids.count == 1 ? "message" : "messages") marked as read" + (left > 0 ? ". \(rest)" : ""))
    }

    /// Only the tab: what the others have stays unread.
    private func markTabRead(in mailbox: MailboxID) {
        let split = splits.selected
        Task {
            // The newest message may not have been given to a tab yet.
            await splits.update()
            guard let ids = splits.tab(split)?.unread, !ids.isEmpty else { return showNotice("There are no unread messages here.") }
            perform(.setRead(ids, true), undoTitle: "Mark All as Read",
                    done: "\(ids.count) \(ids.count == 1 ? "message" : "messages") in \(splits.title(of: split)) marked as read")
        }
    }
}
