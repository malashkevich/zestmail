import ZestCore
import ZestEngine
import ZestSmartInbox
import ZestStore
import Foundation
import Observation

/// A list section. Important and New hold mail not looked at yet, Seen holds the rest.
/// Important exists only in the inbox in Smart mode.
struct ListSection: Identifiable, Equatable {
    enum Kind: String { case important, new, seen }
    var kind: Kind
    /// One per conversation: its newest message with the marks of all of them.
    var rows: [MessageRow]
    /// nil means the section can't be collapsed. Only Smart Inbox sections can.
    var isCollapsed: Bool?
    var id: Kind { kind }
}

/// Messages of the selected container: rows from the database (by observation), older ones loaded through the
/// engine.
///
/// New mail and the results of actions appear by themselves; the model never rereads anything by hand.
@Observable @MainActor
final class MessageListModel {
    enum State: Equatable {
        case idle
        /// There is nothing to show and the first page has not loaded yet.
        case loading
        case loaded
        case failed(String)
    }

    /// A part of Inbox, see `SplitsModel`.
    struct Tab: Equatable {
        /// nil: the main one.
        var split: SplitID?
        /// Newest first. nil: not known yet.
        var messages: [MessageID]?
    }

    /// By how many rows the list grows at a time. Larger than the engine's page, so a page always fits.
    private static let step = 100
    /// How long a message that lost the selection stays in its previous section.
    private static let releaseDelay: Duration = .milliseconds(300)

    private(set) var mailboxID: MailboxID?
    /// nil: Inbox is not divided. Other containers never are.
    private var tab: Tab?
    /// The open conversation stays in the tab until it is left, even if the split no longer finds it: it was unread, for
    /// example. The other messages here are on their way out.
    private var pinned: [MessageID] = []
    /// The last page from the server brought nothing for this tab.
    private var isPageElsewhere = false
    /// All loaded messages, newest first. On the screen those of one thread are a single row, see `sections`.
    private(set) var rows: [MessageRow] = []
    /// `rows` and, in the inbox, what has come back there and is not among them.
    private var listed: [MessageRow] = []
    /// Conversations that stand above the others because of a time, not of their date.
    private var returned: [ReturnedConversation] = []
    private var returnedOf: [ListConversation.ID: ScheduledItem] = [:]
    /// Non-empty sections from top to bottom. "New" has unread messages and messages opened from this section.
    private(set) var sections: [ListSection] = []
    /// The user's decisions for Smart Inbox: mode, VIPs, marks.
    private(set) var inbox = InboxState()
    /// Why messages are considered important. Empty if the list is not divided by importance.
    private(set) var classifications: [MessageID: InboxClassification] = [:]
    /// The order of rows on the screen, without collapsed sections.
    private(set) var displayOrder: [MessageID] = []
    /// The first load or a catch-up synchronization of the open container is running.
    private(set) var isOpening = false
    private(set) var isLoadingMore = false
    private(set) var loadMoreError: String?

    private let store: Store
    private let engine: SyncEngine
    private let account: AccountID
    private let owner: String
    private let settings: MailboxSettings
    private var positions: [MessageID: Int] = [:]
    private(set) var conversations: [ListConversation] = []
    private var conversationAt: [ConversationKey: Int] = [:]
    /// Finds out which tab the messages that have just come belong to. Set by the session.
    @ObservationIgnored var updateTabs: () async -> Void = {}
    /// The rows have changed; the conversations before it, and which of them stood there regardless of their date.
    @ObservationIgnored var onConversationsChanged: ([ListConversation], _ returned: Set<ConversationKey>) -> Void = { _, _ in }
    private var conversationOf: [MessageID: Int] = [:]
    /// Drafts are written one by one even in one thread.
    private(set) var groupsByThread = true
    private var paging = MailboxPaging()
    private var limit = MessageListModel.step
    /// Smart Inbox sorts everything in the database at once, up to this many messages. Otherwise Important
    /// would only know about mail already scrolled to, and would look empty.
    private static let smartWindow = 2000
    private var window: Int { isSmart ? max(limit, Self.smartWindow) : limit }
    private var openError: String?

    /// The section a conversation is held in although its read flag is already different (true means "New").
    private var held: [ListConversation.ID: Bool] = [:]
    private var selectedConversation: ListConversation.ID?
    private(set) var isInbox = false
    private var classifier: InboxClassifier
    private var collapsed: Set<ListSection.Kind> {
        didSet { settings.set(collapsed.map(\.rawValue), for: .collapsedSections) }
    }

    private var inboxTask: Task<Void, Never>?
    private var rowsTask: Task<Void, Never>?
    private var pagingTask: Task<Void, Never>?
    private var openTask: Task<Void, Never>?
    private var moreTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    /// Grows on every change of container: the engine's responses for the previous one are discarded.
    private var generation = 0

    init(store: Store, engine: SyncEngine, account: AccountID, owner: String, settings: MailboxSettings) {
        self.store = store
        self.engine = engine
        self.account = account
        self.owner = owner
        self.settings = settings
        classifier = InboxClassifier(owner: owner, state: InboxState())
        collapsed = Set(settings.strings(.collapsedSections).compactMap(ListSection.Kind.init(rawValue:)))
    }

    /// Start watching the Smart Inbox settings. The first read is synchronous so that the list is arranged at
    /// once.
    func start() {
        guard inboxTask == nil else { return }
        let query = store.inboxState(of: account)
        if let state = try? query.fetchNow() { apply(state) }
        inboxTask = Task { [weak self] in
            do {
                for try await state in query.values {
                    guard let self, !Task.isCancelled else { return }
                    self.apply(state)
                }
            } catch {}
        }
    }

    var state: State {
        if mailboxID == nil { return .idle }
        if !rows.isEmpty { return .loaded }
        if isWaitingForTab { return .loading }
        if let openError { return .failed(openError) }
        return paging.firstPageLoaded ? .loaded : .loading
    }

    /// The container could not be refreshed, but messages from the database are on the screen.
    var refreshError: String? { rows.isEmpty ? nil : openError }

    /// Whether there is something more to show: in the database or on the server.
    var isSmart: Bool { isInbox && inbox.mode == .smart }

    /// Whether to load older messages on scrolling. When a section is collapsed, new pages could go into it
    /// entirely, and the list would download mail without showing anything: then only by a button.
    /// The same goes for pages with nothing for the tab on the screen.
    var loadsMoreByItself: Bool { !sections.contains { $0.isCollapsed == true } && (!isPageElsewhere || isCutOff) }

    /// Everything the server has is in the database.
    var isComplete: Bool { paging.reachedEnd }

    var hasMore: Bool { mailboxID != nil && !isWaitingForTab && (isCutOff || !paging.reachedEnd) }

    func row(for id: MessageID) -> MessageRow? {
        positions[id].map { listed[$0] }
    }

    /// The conversation of this message as far as it is in the list.
    func conversation(of id: MessageID) -> ListConversation? {
        conversationOf[id].map { conversations[$0] }
    }

    func conversation(for key: ConversationKey) -> ListConversation? { conversationAt[key].map { conversations[$0] } }

    /// There are older messages in the database than the last row.
    var isCutOff: Bool { shownTab?.messages.map { $0.count > window } ?? (rows.count >= window) }

    private var shownTab: Tab? { isInbox ? tab : nil }
    private var isWaitingForTab: Bool { shownTab.map { $0.messages == nil } ?? false }

    /// What stays the same while the list is the same one, for the scroll position.
    struct Place: Hashable {
        var mailbox: MailboxID?
        var split: SplitID?
    }
    var place: Place { Place(mailbox: mailboxID, split: shownTab?.split) }

    /// The row on the screen that stands for this message.
    func rowID(for id: MessageID) -> MessageID? { conversation(of: id)?.messages[0].id }

    // MARK: - Container

    /// Show a container: at once what is in the database, while the engine checks with the server.
    func show(_ mailbox: MailboxID) {
        reset()
        mailboxID = mailbox
        let role = (try? store.mailbox(mailbox).fetchNow())?.role
        isInbox = role == .inbox
        groupsByThread = role != .drafts
        // The first read is synchronous: the list changes in the same frame, without an empty screen.
        paging = (try? store.paging(of: mailbox).fetchNow()) ?? MailboxPaging()
        apply((try? rowsQuery(mailbox).fetchNow()) ?? [])
        observeRows(of: mailbox)
        observePaging(of: mailbox)
        open(mailbox)
    }

    /// The rows of the container, or of the tab on the screen.
    private func rowsQuery(_ mailbox: MailboxID) -> StoreQuery<[MessageRow]> {
        guard let tab = shownTab else { return store.messages(in: mailbox, limit: window) }
        let part = (tab.messages ?? []).prefix(window), known = Set(part)
        return store.messages(part + pinned.filter { !known.contains($0) }, in: mailbox)
    }

    /// Another tab of Inbox, or a change in the one on the screen.
    /// - Parameter returned: the conversations of the tab that have come back to Inbox: from snooze, or because nobody has replied.
    func setTab(_ new: Tab?, returned: [ReturnedConversation]) {
        let old = tab, hasReturned = returned != self.returned
        tab = new
        self.returned = returned
        guard isInbox, let mailboxID, new != old else {
            if isInbox, hasReturned { arrange() }
            return
        }
        guard new?.split != old?.split || (new == nil) != (old == nil) || old?.messages == nil else {
            // What has come or gone in the same tab. Read off the main thread: this happens with every new message.
            observeRows(of: mailboxID)
            if hasReturned { arrange() }
            return
        }
        if new?.split != old?.split {
            generation += 1
            moreTask?.cancel()
            isLoadingMore = false
            loadMoreError = nil
            isPageElsewhere = false
            limit = Self.step
            held = [:]
            pinned = []
        }
        rows = (try? rowsQuery(mailboxID).fetchNow()) ?? []
        arrange()
        observeRows(of: mailboxID)
    }

    func clear() { reset() }

    /// Stop observations and waits. The shown rows stay.
    func cancel() {
        inboxTask?.cancel()
        stopMailbox()
    }

    private func stopMailbox() {
        generation += 1
        for task in [rowsTask, pagingTask, openTask, moreTask, releaseTask] { task?.cancel() }
        isOpening = false
        isLoadingMore = false
    }

    /// Open the container once more after an error.
    func retry() {
        guard let mailboxID, !isOpening else { return }
        open(mailboxID)
    }

    /// The connection is back: retry what failed. Does nothing if there were no errors.
    func retryIfFailed() {
        loadMoreError = nil
        if openError != nil { retry() }
    }

    private func reset() {
        stopMailbox()
        mailboxID = nil
        isInbox = false
        limit = Self.step
        paging = MailboxPaging()
        openError = nil
        loadMoreError = nil
        held = [:]
        selectedConversation = nil
        pinned = []
        isPageElsewhere = false
        apply([])
    }

    private func open(_ mailbox: MailboxID) {
        let current = generation, engine = self.engine
        isOpening = true
        openError = nil
        openTask = Task { [weak self] in
            var failure: String?
            do {
                try await engine.open(mailbox)
            } catch is CancellationError {
            } catch {
                failure = ErrorText.describe(error)
            }
            guard let self, current == self.generation else { return }
            self.isOpening = false
            self.openError = failure
        }
    }

    private func observeRows(of mailbox: MailboxID) {
        rowsTask?.cancel()
        let query = rowsQuery(mailbox)
        rowsTask = Task { [weak self] in
            do {
                for try await rows in query.values {
                    guard let self, !Task.isCancelled else { return }
                    self.apply(rows)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.openError = ErrorText.describe(error)
            }
        }
    }

    private func observePaging(of mailbox: MailboxID) {
        let query = store.paging(of: mailbox)
        pagingTask = Task { [weak self] in
            do {
                for try await paging in query.values {
                    guard let self, !Task.isCancelled else { return }
                    // A page and its rows arrive through two observations. Without this "No Messages" would
                    // flash between them.
                    if paging.firstPageLoaded, self.rows.isEmpty,
                       let rows = try? self.rowsQuery(mailbox).fetchNow() {
                        self.apply(rows)
                    }
                    self.paging = paging
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.openError = ErrorText.describe(error)
            }
        }
    }

    // MARK: - Loading more

    /// Show older messages: first from the database, and when those run out, from the server.
    func loadMore() {
        guard let mailboxID, hasMore, !isLoadingMore else { return }
        let current = generation
        isLoadingMore = true
        loadMoreError = nil
        moreTask = Task { [weak self] in
            var failure: String?
            do {
                try await self?.extend(mailboxID, generation: current)
            } catch is CancellationError {
            } catch {
                failure = ErrorText.describe(error)
            }
            guard let self, current == self.generation else { return }
            self.isLoadingMore = false
            self.loadMoreError = failure
        }
    }

    private func extend(_ mailbox: MailboxID, generation current: Int) async throws {
        // The task does not start immediately: the container may have been changed by then.
        guard current == generation else { return }
        let shown = rows.count
        if isCutOff {
            limit = window + Self.step
            let more = try await rowsQuery(mailbox).fetch()
            guard current == generation else { return }
            apply(more)
            observeRows(of: mailbox)
            if more.count > shown { return }
        }
        guard !paging.reachedEnd else { return }
        // Room for a page from the server, otherwise its rows would not get into the observed query.
        if window < rows.count + Self.step {
            limit = rows.count + Self.step
            observeRows(of: mailbox)
        }
        try await engine.loadMore(mailbox)
        // Read the rest ourselves so that the rows and the end of loading appear together: otherwise the list
        // footer, still on the screen, would request one more page.
        // What of it belongs to the tab has to be found out first.
        if shownTab != nil { await updateTabs() }
        guard current == generation else { return }
        let more = try await rowsQuery(mailbox).fetch()
        let paging = try await store.paging(of: mailbox).fetch()
        guard current == generation else { return }
        apply(more)
        isPageElsewhere = shownTab != nil && more.count <= shown
        self.paging = paging
    }

    // MARK: - Sections

    /// The session reports the selection before the message is marked read: the open message stays in its
    /// section until the selection leaves it.
    func selectionChanged(to id: MessageID?) {
        let conversation = id.flatMap(conversation(of:))
        selectedConversation = conversation?.id
        if let conversation, held[conversation.id] == nil { held[conversation.id] = isNew(conversation) }
        if shownTab != nil, let conversation {
            let known = Set(pinned)
            pinned += conversation.messages.map(\.id).filter { !known.contains($0) }
        }
        releaseTask?.cancel()
        guard held.keys.contains(where: { $0 != conversation?.id }) else { return }
        // Release the previous message with a delay. If it is being archived, the selection leaves before the
        // row disappears from the database, and without the delay it would flash in "Seen".
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: Self.releaseDelay)
            guard let self, !Task.isCancelled else { return }
            self.held = self.held.filter { $0.key == self.selectedConversation }
            self.regroup()
            self.unpin()
        }
    }

    /// The conversations that were open go where the splits say.
    private func unpin() {
        let kept = Set(selectedConversation.flatMap(conversation(for:))?.messages.map(\.id) ?? [])
        let old = pinned
        pinned = pinned.filter(kept.contains)
        guard pinned != old, let mailboxID, let messages = shownTab?.messages.map(Set.init), old.contains(where: { !messages.contains($0) && !kept.contains($0) }) else { return }
        observeRows(of: mailboxID)
    }

    private func apply(_ rows: [MessageRow]) {
        guard rows != self.rows else { return }
        self.rows = rows
        arrange()
    }

    private func arrange() {
        listed = rows
        if isInbox, !returned.isEmpty {
            let known = Set(rows.map(\.id)), missing = returned.flatMap(\.rows).filter { !known.contains($0.id) }
            if !missing.isEmpty { listed = (rows + missing).sorted { ($0.date, $0.id.rawValue) > ($1.date, $1.id.rawValue) } }
        }
        var positions: [MessageID: Int] = [:]
        positions.reserveCapacity(listed.count)
        for (offset, row) in listed.enumerated() { positions[row.id] = offset }
        self.positions = positions
        let old = conversations, wasReturned = Set(returnedOf.keys)
        conversations = ListConversation.group(listed, byThread: groupsByThread)
        returnedOf = [:]
        if isInbox, !returned.isEmpty {
            for item in returned {
                for row in item.rows { returnedOf[row.threadID.map { .thread($0) } ?? .message(row.id)] = item.item }
            }
            func date(_ conversation: ListConversation) -> Date { max(returnedOf[conversation.id]?.returnedAt ?? .distantPast, conversation.messages[0].date) }
            conversations = conversations.enumerated().sorted { a, b in
                let (first, second) = (date(a.element), date(b.element))
                return first == second ? a.offset < b.offset : first > second
            }.map(\.element)
        }
        conversationOf = [:]
        conversationAt = [:]
        for (offset, conversation) in conversations.enumerated() {
            conversationAt[conversation.id] = offset
            for message in conversation.messages { conversationOf[message.id] = offset }
        }
        regroup()
        onConversationsChanged(old, wasReturned)
    }

    private func apply(_ state: InboxState) {
        guard state != inbox else { return }
        let before = window
        inbox = state
        if window != before, let mailboxID { observeRows(of: mailboxID) }
        classifier = InboxClassifier(owner: owner, state: state)
        regroup()
    }

    func toggleCollapsed(_ kind: ListSection.Kind) {
        if collapsed.remove(kind) == nil { collapsed.insert(kind) }
        regroup()
    }

    /// The message is about to change section: the new one must be open, or the message would seem to vanish.
    func reveal(important: Bool) {
        guard isSmart else { return }
        let before = collapsed
        collapsed.subtract(important ? [.important] : [.new, .seen])
        if collapsed != before { regroup() }
    }

    /// Not looked at: unread, or back and not opened since.
    private func isNew(_ conversation: ListConversation) -> Bool {
        !conversation.row.isRead || returnedOf[conversation.id].map { !$0.isSeen } ?? false
    }

    func isInImportant(_ id: MessageID) -> Bool {
        sections.first { $0.kind == .important }?.rows.contains { $0.id == id } ?? false
    }

    private func regroup() {
        var groups: [ListSection.Kind: [MessageRow]] = [:]
        var classifications: [MessageID: InboxClassification] = [:]
        for conversation in conversations {
            let row = conversation.row
            var kind: ListSection.Kind = held[conversation.id] ?? isNew(conversation) ? .new : .seen
            if isSmart {
                let result = classifier.classify(conversation)
                classifications[row.id] = result
                // Mail that was looked at moves to Seen. Mail marked by hand stays until the mark is removed.
                if result.group == .important, kind == .new || result.isManual { kind = .important }
                // What has come back belongs at the very top, not under the important mail.
                if kind == .new, returnedOf[conversation.id] != nil { kind = .important }
            }
            groups[kind, default: []].append(row)
        }
        let sections = [ListSection.Kind.important, .new, .seen].compactMap { kind in
            groups[kind].map { ListSection(kind: kind, rows: $0, isCollapsed: isSmart ? collapsed.contains(kind) : nil) }
        }
        if self.sections != sections { self.sections = sections }
        if self.classifications != classifications { self.classifications = classifications }
        displayOrder = sections.filter { $0.isCollapsed != true }.flatMap { $0.rows.map(\.id) }
    }
}

/// A list row as the rules see it. The local id is enough for them.
private struct ClassifiedRow: InboxClassifiable {
    let id: RemoteMessageID
    let from: [EmailAddress]
    let to: [EmailAddress]
    let isFlagged: Bool

    init(_ row: MessageRow) {
        id = RemoteMessageID(String(row.id.rawValue))
        from = row.from; to = row.to; isFlagged = row.isFlagged
    }
}

extension InboxClassifier {
    /// The latest decision made by hand counts for the whole conversation. Without one, an unread message that is
    /// important makes it important.
    func classify(_ conversation: ListConversation) -> InboxClassification {
        let newest = classify(ClassifiedRow(conversation.messages[0]))
        guard conversation.messages.count > 1, !newest.isManual else { return newest }
        let older = conversation.messages.dropFirst().map { (isRead: $0.isRead, result: classify(ClassifiedRow($0))) }
        return older.first { $0.result.isManual }?.result
            ?? (newest.group == .important ? newest : older.first { !$0.isRead && $0.result.group == .important }?.result ?? newest)
    }

    init(owner: String, state: InboxState) {
        self.init(owner: owner, aliases: state.aliases,
                  correspondents: state.savedContacts.map { InboxCorrespondent(email: $0, isSaved: true) }, preferences: InboxPreferences(
            vip: state.vips, sentTo: Array(state.writtenTo),
            marks: state.marks.map { InboxMark(messageID: RemoteMessageID(String($0.key.rawValue)), isImportant: $0.value) }))
    }
}
