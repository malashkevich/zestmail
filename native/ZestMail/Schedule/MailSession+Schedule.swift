import Foundation
import ZestCore
import ZestEngine
import ZestStore

// Snoozing, reminders and sending later. They work only while the app is running, see `SyncEngine`.
extension MailSession {
    // MARK: - Conversations

    /// Out of the inbox until this moment, or until somebody replies.
    /// - Parameter conversations: here and below, how many there are, if `ids` already has all their messages.
    func snooze(_ ids: [MessageID], until date: Date, conversations: Int? = nil) {
        let count = conversations ?? ids.count, ids = wholeConversations(ids, areWhole: conversations != nil)
        // In other lists of an account with labels the conversation stays where it is.
        let leaves = !search.isActive && (capabilities.containerKind == .folders || selectedMailboxRole == .inbox)
        if leaves, selectedMailboxID != sidebar.snoozedID { moveSelection(awayFrom: ids) }
        run(undoTitle: "Snooze", done: phrase(count, "snoozed until \(MailFormat.laterDate(date))")) { try await $0.snooze(ids, until: date) }
    }

    /// Back to the inbox now.
    func unsnooze(_ ids: [MessageID], conversations: Int? = nil) {
        let count = conversations ?? ids.count, ids = wholeConversations(ids, areWhole: conversations != nil)
        if !search.isActive, selectedMailboxID == sidebar.snoozedID { moveSelection(awayFrom: ids) }
        run(undoTitle: "Unsnooze", done: phrase(count, "moved to Inbox")) { try await $0.unsnooze(ids) }
    }

    /// Brings the conversations back if nobody replies by then. Those that already have a reply are skipped.
    func remind(_ ids: [MessageID], at date: Date) {
        act("We’ll remind you \(MailFormat.laterDate(date)) if nobody replies") { try await $0.remind(ids, at: date) }
    }

    func cancelReminder(_ item: ScheduledItem) {
        if selectedMessageID == item.message { selectedMessageID = nil }
        act("Reminder removed") { try await $0.cancelReminder(item.id) }
    }

    /// Something that has no undo of its own.
    private func act(_ done: String, _ action: @escaping @Sendable (SyncEngine) async throws -> Void) {
        let engine = self.engine
        Task {
            do {
                try await action(engine)
                showActionToast(done, canUndo: false)
            } catch is CancellationError {
                return
            } catch {
                showNotice(ErrorText.describe(error))
            }
        }
    }

    // MARK: - Choosing the moment

    /// The chosen rows, or the open one.
    private var targetRows: [MessageRow] { hasSelection ? pickedRows : selectedMessageID.flatMap(row(for:)).map { [$0] } ?? [] }

    /// Whether the chosen conversations or the open one can be snoozed. Of several, at least one.
    var canSnoozeSelected: Bool {
        openActions?.canSnooze == true && targetRows.contains { !schedule.isOnlyReminder($0) }
    }

    /// They wait in Snoozed.
    var canUnsnoozeSelected: Bool {
        guard openActions?.canSnooze == true, let snoozed = sidebar.snoozedID else { return false }
        if !search.isActive, selectedMailboxID == snoozed { return true }
        return targetRows.contains { schedule.waiting(.snooze, for: $0) != nil }
    }

    /// The latest message is the user's, so there is a reply to wait for. Of several, the engine finds those that are.
    var canRemindSelected: Bool {
        if hasSelection { return openActions?.role == .sent || targetRows.allSatisfy(schedule.isOnlyReminder) }
        guard let row = reader.currentRow, !row.isDraft, openActions?.role != .trash, openActions?.role != .junk else { return false }
        let latest = conversation.messages.map(\.row).filter { !$0.isDraft }.max { $0.date < $1.date }
        return isOwn((latest.flatMap { $0.date > row.date ? $0 : nil } ?? row).from.first)
    }

    func pickLater(_ kind: LaterRequest.Kind, for ids: [MessageID], conversations: Int? = nil, at anchor: MailboxPicker.Anchor) {
        // Those in Inbox only because nobody has replied have nothing there to snooze.
        let (reminders, others) = kind == .snooze ? splitReminders(ids) : ([], ids)
        let ids = others, conversations = conversations.map { $0 - reminders.count }
        guard !ids.isEmpty else { return }
        let isSnoozed = ids.contains { id in row(for: id).map { schedule.waiting(.snooze, for: $0) != nil } ?? false }
            || (!search.isActive && selectedMailboxID != nil && selectedMailboxID == sidebar.snoozedID)
        laterRequest = LaterRequest(kind: kind, anchor: anchor, messages: ids, conversations: conversations, isSnoozed: isSnoozed)
    }

    /// H offers a reminder instead of snoozing: the open conversation ends with the user's own message.
    var remindsInsteadOfSnoozing: Bool { !canSnoozeSelected && canRemindSelected }

    /// H: snoozes the chosen conversations or the open one; for a message of the user's own, offers a reminder.
    func pickLaterForSelected() {
        catchUpWithSelection()
        if canSnoozeSelected { pickLaterForSelected(.snooze) } else if canRemindSelected { pickLaterForSelected(.remind) }
    }

    func pickLaterForSelected(_ kind: LaterRequest.Kind) {
        if let targets = selectedTargets { pickLater(kind, for: targets.messages, conversations: targets.conversations, at: .toolbar) }
    }

    func unsnoozeSelected() {
        if canUnsnoozeSelected, let targets = selectedTargets { unsnooze(targets.messages, conversations: targets.conversations) }
    }

    // MARK: - Scheduled messages

    func messageScheduled(at date: Date) { showActionToast("Will be sent \(MailFormat.laterDate(date))", canUndo: false) }

    func sendNow(_ draft: DraftID) {
        let delay = preferences.undoSendDelay
        resolveDraft {
            try await $0.engine.send(draft, undoDelay: delay)
            $0.messageQueued(draft)
        }
    }

    func reschedule(_ draft: DraftID, at date: Date) {
        resolveDraft {
            try await $0.engine.schedule(draft, at: date)
            $0.messageScheduled(at: date)
        }
    }

    // MARK: - Lists

    func show(_ place: SchedulePlace) {
        search.clear()
        guard self.place != place else { return }
        selectedMailboxID = nil
        selectedMessageID = nil
        resetSelection()
        screening.isOpen = false
        self.place = place
    }

    /// Which list the sidebar shows as empty even though nothing is planned any more: the open one stays.
    func isShown(_ place: SchedulePlace) -> Bool { self.place == place || !schedule.items(in: place).isEmpty }

    // MARK: - Folders and labels

    /// What a folder of the user is called here, by the backend's capabilities only.
    var mailboxWord: String { capabilities.containerKind == .labels ? "Label" : "Folder" }

    func askForNewMailbox(in parent: MailboxNode? = nil) { mailboxQuestion = .create(parent: parent?.id, parentTitle: parent?.title) }
    func askToRename(_ node: MailboxNode) { mailboxQuestion = .rename(node.id, title: node.title) }
    func askToDelete(_ node: MailboxNode) { mailboxQuestion = .delete(node.id, title: node.title, hasChildren: node.children != nil) }

    /// Also the snoozed conversations have a mailbox, but it is the app's own.
    func canManage(_ node: MailboxNode) -> Bool { capabilities.managesMailboxes && node.role == nil && node.id != sidebar.snoozedID }

    /// - Parameter then: with the new mailbox, when it is in the sidebar.
    func createMailbox(named name: String, in parent: MailboxID? = nil, then: @escaping @MainActor (MailboxID) -> Void = { _ in }) {
        changeMailboxes("Couldn’t create “\(name)”.") { session in
            let id = try await session.engine.createMailbox(named: name, in: parent)
            if let parent { session.sidebar.expanded.insert(parent) }
            session.sidebar.reload()
            then(id)
        }
    }

    func renameMailbox(_ id: MailboxID, to name: String) {
        changeMailboxes("Couldn’t rename the \(mailboxWord.lowercased()).") { try await $0.engine.renameMailbox(id, to: name) }
    }

    func deleteMailbox(_ id: MailboxID) {
        let title = sidebar.node(for: id)?.title ?? ""
        changeMailboxes("Couldn’t delete “\(title)”.") { session in
            try await session.engine.deleteMailbox(id)
            session.sidebar.reload()
            // It may have been open, or one inside it.
            if let open = session.selectedMailboxID, session.sidebar.node(for: open) == nil { session.openInbox() }
            session.showActionToast("\(session.mailboxWord) “\(title)” deleted", canUndo: false)
        }
    }

    private func changeMailboxes(_ failure: String, _ action: @escaping @MainActor (MailSession) async throws -> Void) {
        Task {
            do {
                try await action(self)
            } catch is CancellationError {
                return
            } catch {
                showNotice("\(failure) \(ErrorText.describe(error))")
            }
        }
    }
}
