import ZestCore
import ZestEngine
import ZestSmartInbox
import ZestStore
import Foundation
import Observation

/// A list section. Seen holds what has been looked at; the rest is in New, and in the inbox in Smart mode in Important,
/// People, Notifications and Newsletters.
struct ListSection: Identifiable, Equatable {
    typealias Kind = InboxGroup
    var kind: Kind
    /// One per conversation: its newest message with the marks of all of them.
    var rows: [MessageRow]
    /// nil means the section can't be collapsed. Only Smart Inbox sections can.
    var isCollapsed: Bool?
    var id: Kind { kind }
}

/// What one row shows. An object of its own, so that a flag or a new message draws one row again and not the list.
@Observable @MainActor
final class ListRow {
    let key: ConversationKey
    /// The newest message of the conversation with the marks of all of them.
    fileprivate(set) var message: MessageRow
    /// What kind of mail it is. Only in Seen: everywhere else the section says it.
    fileprivate(set) var category: InboxCategory?
    /// Why it is in Important; nil in the other sections.
    fileprivate(set) var reason: InboxReason?

    fileprivate init(key: ConversationKey, message: MessageRow, category: InboxCategory?, reason: InboxReason?) {
        self.key = key; self.message = message; self.category = category; self.reason = reason
    }
}

/// What stands in the list, from top to bottom. It says where the rows are and not what is in them: as long as it is the
/// same, nothing in the list moves.
enum ListItem: Equatable {
    case header(ListSection.Kind, count: Int, isCollapsed: Bool?)
    /// `previous` is the row right above in the same section; nil for the first one. A section is a band of its own: its header opens
    /// it, or the first row where there is no header, and the last row closes it.
    case row(ListRow, previous: ConversationKey?, opensSection: Bool, closesSection: Bool)

    static func == (a: ListItem, b: ListItem) -> Bool {
        switch (a, b) {
        case let (.header(kind, count, isCollapsed), .header(kind2, count2, isCollapsed2)): kind == kind2 && count == count2 && isCollapsed == isCollapsed2
        case let (.row(row, previous, opens, closes), .row(row2, previous2, opens2, closes2)):
            row === row2 && previous == previous2 && opens == opens2 && closes == closes2
        default: false
        }
    }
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
    /// A change of more rows than this is a new list rather than something that happened to the old one: it does not move.
    private static let motionLimit = 300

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
    /// `rows` has nothing. For the views that need only this: `rows` changes with every flag.
    private(set) var isEmpty = true
    /// `rows` and, in the inbox, what has come back there and is not among them.
    private var listed: [MessageRow] = []
    /// Conversations that stand above the others because of a time, not of their date.
    private var returned: [ReturnedConversation] = []
    private var returnedOf: [ListConversation.ID: ScheduledItem] = [:]
    /// Non-empty sections from top to bottom. Those above "Seen" have unread messages and messages opened from there.
    private(set) var sections: [ListSection] = []
    /// The same as the list draws it, without the rows of collapsed sections.
    private(set) var items: [ListItem] = []
    /// The rows of `items`. A conversation keeps its own while it is in the list.
    @ObservationIgnored private var itemRows: [ConversationKey: ListRow] = [:]
    /// The row of the selected message, if the list has it.
    private(set) var selectedKey: ConversationKey?
    @ObservationIgnored private var selectedMessage: MessageID?
    /// The user's decisions for Smart Inbox: mode, VIPs, marks.
    private(set) var inbox = InboxState()
    /// What kind of mail a row is and why it is important, by the newest message. Empty if the list is not in Smart mode.
    private(set) var classifications: [MessageID: InboxClassification] = [:]
    /// The conversations that went to another section the last time any did. They pass above the rows on their way.
    private(set) var travellers: Set<ConversationKey> = []
    private var groupOf: [ConversationKey: ListSection.Kind] = [:]
    /// What the rules have said about the conversations as they are now. The rules read the addresses of every message, and a
    /// change is usually about one conversation of many.
    @ObservationIgnored private var classified: [ConversationKey: Classified] = [:]
    private struct Classified {
        var conversation: ListConversation
        var result: InboxClassification
    }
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

    /// What a conversation was when it was opened. It stays in its section until it is left, although it has been read since,
    /// and opening it may have told more about it.
    private struct Hold {
        var isNew: Bool
        var category: InboxCategory?
    }
    private var held: [ListConversation.ID: Hold] = [:]
    private var selectedConversation: ListConversation.ID?
    private(set) var isInbox = false
    /// In Sent and Drafts it matters more who the message is to than who it is from.
    private(set) var showsRecipients = false
    @ObservationIgnored private var classifier: InboxClassifier { didSet { classified = [:] } }
    /// The place for a ranker that knows more than the rules. It gets the ids of `MessageRow` as text. Its answers are kept while
    /// the conversation is the same: once it has learned more, set it again.
    @ObservationIgnored var ranker: InboxRanker? {
        didSet {
            classifier = InboxClassifier(owner: owner, state: inbox, ranker: ranker)
            regroup()
        }
    }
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
        if !isEmpty { return .loaded }
        if isWaitingForTab { return .loading }
        if let openError { return .failed(openError) }
        return paging.firstPageLoaded ? .loaded : .loading
    }

    /// The container could not be refreshed, but messages from the database are on the screen.
    var refreshError: String? { isEmpty ? nil : openError }

    /// The inbox is divided by what kind of mail it is.
    var isSmart: Bool { isInbox && inbox.mode == .smart }

    /// Whether to load older messages on scrolling. When a section is collapsed, new pages could go into it
    /// entirely, and the list would download mail without showing anything: then only by a button.
    /// The same goes for pages with nothing for the tab on the screen.
    var loadsMoreByItself: Bool { !sections.contains { $0.isCollapsed == true } && (!isPageElsewhere || isCutOff) }

    /// Everything the server has is in the database.
    var isComplete: Bool { paging.reachedEnd }

    /// Whether there is something more to show: in the database or on the server.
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

    /// The conversation of a row. Unlike the id of the row, it stays the same when a new message comes.
    func key(of row: MessageRow) -> ConversationKey {
        groupsByThread ? row.threadID.map { .thread($0) } ?? .message(row.id) : .message(row.id)
    }

    // MARK: - Container

    /// Show a container: at once what is in the database, while the engine checks with the server.
    func show(_ mailbox: MailboxID) {
        reset()
        mailboxID = mailbox
        let role = (try? store.mailbox(mailbox).fetchNow())?.role
        isInbox = role == .inbox
        groupsByThread = role != .drafts
        showsRecipients = role == .sent || role == .drafts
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
            if isInbox, hasReturned { arrange(rows, canMove: true) }
            return
        }
        guard new?.split != old?.split || (new == nil) != (old == nil) || old?.messages == nil else {
            // What has come or gone in the same tab. Read off the main thread: this happens with every new message.
            observeRows(of: mailboxID)
            if hasReturned { arrange(rows, canMove: true) }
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
        arrange((try? rowsQuery(mailboxID).fetchNow()) ?? [], canMove: false)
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
                    self.apply(rows, canMove: true)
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
        selectedMessage = id
        set(\.selectedKey, conversation?.id)
        selectedConversation = conversation?.id
        if let conversation, held[conversation.id] == nil {
            held[conversation.id] = Hold(isNew: isNew(conversation, returnedOf: returnedOf), category: classifications[conversation.messages[0].id]?.category)
        }
        if shownTab != nil, let conversation {
            let known = Set(pinned)
            pinned += conversation.messages.map(\.id).filter { !known.contains($0) }
        }
        releaseTask?.cancel()
        guard held.keys.contains(where: { $0 != conversation?.id }) else { return }
        // Release the previous message with a delay: the eye has time to see where it goes, and a walk through the list with
        // the keys moves nothing under the user until it stops. If it is being archived, the selection leaves before the row
        // disappears from the database, and without the delay it would flash in "Seen".
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: Motion.settleDelay)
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

    // MARK: - Motion

    /// Everything that the rows on the screen are drawn from changes in one animation, or none of it does: a part changed
    /// outside would draw the list anew at once, and nothing would be left to move.
    private func change(animated: Bool, _ body: () -> Void) {
        PerfCount.note(.listChange)
        guard animated else { return body() }
        PerfCount.note(.listMotion)
        #if DEBUG
        movements += 1
        #endif
        withMotion(Motion.layout, body)
    }
    #if DEBUG
    /// How many times the list has moved its rows instead of showing them anew.
    @ObservationIgnored private(set) var movements = 0
    #endif

    /// Something has happened to the list on the screen: a message came, left or was read. Not so when the list has just
    /// been opened, when older mail is being added to its end, or when it is another list altogether.
    private func isMovement(to new: [MessageRow]) -> Bool {
        guard !rows.isEmpty, !isLoadingMore, !isOpening else { return false }
        return Set(rows.map(\.id)).symmetricDifference(new.map(\.id)).count <= Self.motionLimit
    }

    /// Every reader of a property is drawn again when it is assigned, whatever the value: only a different one is.
    private func set<Value: Equatable>(_ property: ReferenceWritableKeyPath<MessageListModel, Value>, _ value: Value) {
        if self[keyPath: property] != value { self[keyPath: property] = value }
    }

    private func apply(_ rows: [MessageRow], canMove: Bool = false) {
        guard rows != self.rows else { return }
        arrange(rows, canMove: canMove && isMovement(to: rows))
    }

    /// Everything is worked out first and assigned after that: only then is it known whether anything moves.
    private func arrange(_ rows: [MessageRow], canMove: @autoclosure () -> Bool) {
        var listed = rows
        if isInbox, !returned.isEmpty {
            let known = Set(rows.map(\.id)), missing = returned.flatMap(\.rows).filter { !known.contains($0.id) }
            if !missing.isEmpty { listed = (rows + missing).sorted { ($0.date, $0.id.rawValue) > ($1.date, $1.id.rawValue) } }
        }
        var positions: [MessageID: Int] = [:]
        positions.reserveCapacity(listed.count)
        for (offset, row) in listed.enumerated() { positions[row.id] = offset }
        var conversations = ListConversation.group(listed, byThread: groupsByThread)
        var returnedOf: [ListConversation.ID: ScheduledItem] = [:]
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
        var conversationOf: [MessageID: Int] = [:], conversationAt: [ConversationKey: Int] = [:]
        conversationOf.reserveCapacity(listed.count)
        conversationAt.reserveCapacity(conversations.count)
        for (offset, conversation) in conversations.enumerated() {
            conversationAt[conversation.id] = offset
            for message in conversation.messages { conversationOf[message.id] = offset }
        }
        let old = self.conversations, wasReturned = Set(self.returnedOf.keys)
        let next = arrangement(of: conversations, returnedOf: returnedOf, isSmart: isSmart)
        change(animated: next.items != items && canMove()) {
            set(\.rows, rows)
            set(\.isEmpty, rows.isEmpty)
            set(\.listed, listed)
            set(\.positions, positions)
            set(\.conversations, conversations)
            set(\.conversationOf, conversationOf)
            set(\.conversationAt, conversationAt)
            set(\.returnedOf, returnedOf)
            show(next)
            onConversationsChanged(old, wasReturned)
        }
    }

    private func apply(_ state: InboxState) {
        guard state != inbox else { return }
        let before = window
        classifier = InboxClassifier(owner: owner, state: state, ranker: ranker)
        let next = arrangement(of: conversations, returnedOf: returnedOf, isSmart: isInbox && state.mode == .smart)
        // The other mode is another list.
        change(animated: state.mode == inbox.mode && !rows.isEmpty && next.items != items) {
            inbox = state
            show(next)
        }
        if window != before, let mailboxID { observeRows(of: mailboxID) }
    }

    func toggleCollapsed(_ kind: ListSection.Kind) {
        if collapsed.remove(kind) == nil { collapsed.insert(kind) }
        regroup()
    }

    /// The message is about to change section: the new one must be open, or the message would seem to vanish.
    func reveal(_ kinds: Set<ListSection.Kind>) {
        guard isSmart, !collapsed.isDisjoint(with: kinds) else { return }
        collapsed.subtract(kinds)
        regroup()
    }

    /// Not looked at: unread, or back and not opened since.
    private func isNew(_ conversation: ListConversation, returnedOf: [ListConversation.ID: ScheduledItem]) -> Bool {
        conversation.messages.contains { !$0.isRead } || returnedOf[conversation.id].map { !$0.isSeen } ?? false
    }

    func section(_ kind: ListSection.Kind) -> ListSection? { sections.first { $0.kind == kind } }

    func isInImportant(_ id: MessageID) -> Bool {
        conversationOf[id].map { conversations[$0] }.map { $0.messages[0].id == id && groupOf[$0.id] == .important } ?? false
    }

    /// The conversations by section, and what the list shows of them.
    private struct Arrangement {
        var sections: [ListSection] = []
        var classifications: [MessageID: InboxClassification] = [:]
        var groupOf: [ConversationKey: ListSection.Kind] = [:]
        var displayOrder: [MessageID] = []
        var items: [ListItem] = []
        var itemRows: [ConversationKey: ListRow] = [:]
        /// Rows that stay in the list and show something else now.
        var changed: [(row: ListRow, message: MessageRow, category: InboxCategory?, reason: InboxReason?)] = []
    }

    /// The same messages in other sections: something was read and left, folded, or decided about.
    private func regroup() {
        let next = arrangement(of: conversations, returnedOf: returnedOf, isSmart: isSmart)
        change(animated: next.items != items) { show(next) }
    }

    /// Changes nothing that is on the screen.
    private func arrangement(of conversations: [ListConversation], returnedOf: [ListConversation.ID: ScheduledItem], isSmart: Bool) -> Arrangement {
        var next = Arrangement()
        var classified: [ConversationKey: Classified] = [:]
        next.groupOf.reserveCapacity(conversations.count)
        next.itemRows.reserveCapacity(conversations.count)
        if isSmart {
            classified.reserveCapacity(conversations.count)
            next.classifications.reserveCapacity(conversations.count)
        }
        next.sections = groupInbox(conversations.map { (conversation: $0, row: $0.row) }) { conversation, row in
            let hold = held[conversation.id], isNew = hold?.isNew ?? isNew(conversation, returnedOf: returnedOf)
            guard isSmart else {
                next.groupOf[conversation.id] = isNew ? .new : .seen
                return isNew ? .new : .seen
            }
            let known = self.classified[conversation.id].flatMap { $0.conversation == conversation ? $0 : nil }
                ?? Classified(conversation: conversation, result: classifier.classify(conversation))
            classified[conversation.id] = known
            var result = known.result
            if let category = hold?.category, result.basis == .rules { result.category = category }
            next.classifications[row.id] = result
            let group = result.group(isNew: isNew, hasReturned: returnedOf[conversation.id] != nil)
            next.groupOf[conversation.id] = group
            return group
        }.map { ListSection(kind: $0.group, rows: $0.rows.map(\.row), isCollapsed: isSmart ? collapsed.contains($0.group) : nil) }
        self.classified = classified

        // One plain section needs no title: there is nothing to tell it from.
        let hasHeaders = isSmart || next.sections.count > 1
        for section in next.sections {
            if hasHeaders { next.items.append(.header(section.kind, count: section.rows.count, isCollapsed: section.isCollapsed)) }
            guard section.isCollapsed != true else { continue }
            var previous: ConversationKey?
            for message in section.rows {
                let key = key(of: message), classification = next.classifications[message.id]
                let category = section.kind == .seen ? classification?.category : nil
                let reason = section.kind == .important ? classification?.reason : nil
                let row: ListRow
                if let known = itemRows[key] {
                    row = known
                    if row.message != message || row.category != category || row.reason != reason { next.changed.append((row, message, category, reason)) }
                } else {
                    row = ListRow(key: key, message: message, category: category, reason: reason)
                }
                next.itemRows[key] = row
                next.items.append(.row(row, previous: previous, opensSection: !hasHeaders && previous == nil,
                                       closesSection: message.id == section.rows.last?.id))
                next.displayOrder.append(message.id)
                previous = key
            }
        }
        return next
    }

    private func show(_ next: Arrangement) {
        let moved = next.groupOf.filter { key, group in groupOf[key].map { $0 != group } ?? false }
        if !moved.isEmpty { set(\.travellers, Set(moved.keys)) }
        set(\.groupOf, next.groupOf)
        itemRows = next.itemRows
        for (row, message, category, reason) in next.changed {
            if row.message != message { row.message = message }
            if row.category != category { row.category = category }
            if row.reason != reason { row.reason = reason }
        }
        set(\.sections, next.sections)
        set(\.classifications, next.classifications)
        set(\.displayOrder, next.displayOrder)
        set(\.items, next.items)
        set(\.selectedKey, selectedMessage.flatMap(conversation(of:))?.id)
    }
}

/// A list row as the rules see it. The local id is enough for them.
private struct ClassifiedRow: InboxClassifiable {
    let id: RemoteMessageID
    let from: [EmailAddress]
    let to: [EmailAddress]
    let isRead: Bool
    let isFlagged: Bool
    let isBulk: Bool
    let hasInvitation: Bool

    init(_ row: MessageRow) {
        id = RemoteMessageID(String(row.id.rawValue))
        from = row.from; to = row.to; isRead = row.isRead; isFlagged = row.isFlagged
        isBulk = row.isBulk; hasInvitation = row.hasInvitation
    }
}

extension InboxClassifier {
    func classify(_ conversation: ListConversation) -> InboxClassification {
        classify(conversation: conversation.messages.map(ClassifiedRow.init))
    }

    init(owner: String, state: InboxState, ranker: InboxRanker? = nil) {
        // A message may have a decision of either kind, or both.
        let marks = Set(state.marks.keys).union(state.categories.keys).map { id in
            InboxMark(messageID: RemoteMessageID(String(id.rawValue)), isImportant: state.marks[id], category: state.categories[id])
        }
        self.init(owner: owner, aliases: state.aliases,
                  correspondents: state.savedContacts.map { InboxCorrespondent(email: $0, isSaved: true) },
                  preferences: InboxPreferences(vip: state.vips, sentTo: Array(state.writtenTo), marks: marks, senderCategories: state.senderCategories),
                  ranker: ranker)
    }
}
