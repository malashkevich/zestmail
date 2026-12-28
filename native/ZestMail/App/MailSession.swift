import AppKit
import ZestCore
import ZestDesktop
import ZestEngine
import ZestHubspot
import ZestMime
import ZestSearch
import ZestSmartInbox
import ZestStore
import Foundation
import Observation
import WebKit

/// An open mailbox: the database, the engine and the column models. Lives until the user signs out of it. There is
/// one per mailbox; all of them synchronize and notify, but only the one on the screen gets keys (see `AppModel`).
/// What the user left open here is still open when they come back to the mailbox.
///
/// The interface takes data only from `Store` (by observation) and hands actions to `SyncEngine` through this
/// session's methods. The identifiers are local (`MailboxID`, `MessageID`); the interface does not see server
/// ones.
@Observable @MainActor
final class MailSession: Identifiable {
    let email: String
    /// For the screen: the address, and the provider if the address is not enough.
    let name: MailboxName
    /// Which provider serves the mailbox: `account.kind` in the database.
    let kind: String
    let accountID: AccountID
    let capabilities: BackendCapabilities
    let store: Store
    let engine: SyncEngine
    let sidebar: SidebarModel
    let messageList: MessageListModel
    let reader: ReaderModel
    /// The other messages of the open message's thread.
    let conversation: ConversationModel
    let search: SearchModel
    let composers: ComposeWindows
    let directory: PeopleDirectory
    /// nil: this build has no HubSpot app set up.
    let hubspot: HubspotModel?
    let settings: MailboxSettings
    /// The settings shared by all mailboxes.
    let preferences: PreferencesModel
    let remoteImages: RemoteImages
    /// The person beside the open message.
    let person: PersonPanelModel
    /// Mailing lists. Read only while their window is open.
    @ObservationIgnored private(set) lazy var subscriptions = {
        let model = SubscriptionsModel(session: self)
        // Without the question about cleaning up: the window has "Delete All" for that.
        model.blockSender = { [unowned self] list in
            if let key = senderKey(list.sender) { if isBlocked(key) { unblockWhatCovers([key]) } else { block([key]) } }
        }
        return model
    }()
    /// The addresses to write from, and the signatures.
    let senders: SendersModel
    /// Blocked senders, muted conversations and the Screener. The actions are in `MailSession+Screening`.
    let screening: ScreeningModel
    /// The tabs of Inbox. The actions are in `MailSession+Splits`.
    let splits: SplitsModel
    /// Snoozed conversations, reminders and scheduled messages.
    let schedule: ScheduleModel
    private let calendar: CalendarLink?
    private let notifier: MailNotifier

    /// The selected container. Changing it shows its messages and resets the open message.
    var selectedMailboxID: MailboxID? {
        didSet {
            guard selectedMailboxID != oldValue else { return }
            selectedMessageID = nil
            resetSelection()
            if let selectedMailboxID {
                // One list at a time: a mailbox, the Screener, or what is planned.
                screening.isOpen = false
                place = nil
                messageList.show(selectedMailboxID)
            } else {
                messageList.clear()
            }
        }
    }

    /// A list that is not a mailbox, instead of one, see `show(_:)`.
    var place: SchedulePlace?

    /// The selected message. Changing it opens the message in the reader and marks it read.
    var selectedMessageID: MessageID? {
        didSet {
            // Opening a message ends a selection, and the next range starts from it.
            if let selectedMessageID { resetSelection(to: key(of: selectedMessageID)) }
            guard selectedMessageID != oldValue else { return }
            // The list learns about the selection before the message is marked read: an open message must not
            // jump between sections.
            messageList.selectionChanged(to: selectedMessageID)
            if isWalking { showSelectionLater() } else { showSelection() }
            // The next step is most likely to a row beside this one: their bodies are asked for now, also in the middle of a
            // walk, when the reader itself waits.
            if let selectedMessageID {
                let engine = engine, order = displayOrder
                Task { await engine.prefetch(around: selectedMessageID, in: order) }
            }
        }
    }

    /// The reader has not got to the selected message yet: the user is going through the list with the keys.
    @ObservationIgnored private var passing: Task<Void, Never>?
    /// When the key was pressed, in seconds since the system started.
    @ObservationIgnored private var lastStep: TimeInterval?
    @ObservationIgnored private var isWalking = false
    /// Steps closer to each other than this are a walk. A held key repeats every 30 to 90 ms with the usual settings.
    private static let walkPace: TimeInterval = 0.15
    /// How long after the last step of a walk the message is shown.
    private static let walkEnd: Duration = .milliseconds(120)

    /// Conversations chosen together; see `MailSession+Selection`. While there are any, no message is open.
    var selection = ListSelection<ConversationKey>()
    /// All conversations of the mailbox that are on this Mac. Known after ⌘A.
    var everything: [ConversationKey]?
    /// The part of the list column that a command wants the keyboard in.
    private(set) var focusRequest: (field: ListFocus, number: Int) = (.list, 0)

    /// The connection to the server: online, no network, synchronizing. For the status line.
    private(set) var status = EngineStatus()
    /// The server no longer lets this mailbox in, or its credentials are gone. The mail stays readable, and unsent
    /// actions will go to the server after signing in again.
    private(set) var needsSignIn: Bool
    /// The mailbox is on the screen.
    var isActive = false {
        didSet {
            if !isActive { resetSelection(to: selectedMessageID.map(key(of:))) }
            guard isActive, !oldValue else { return }
            if notice != nil { hideNoticeLater() }
            catchUpWithSelection()
            // The time runs only while the message is in front of the user.
            if preferences.value.markAsRead == .delayed { openConversationWasSeen() }
        }
    }
    /// How many actions have not reached the server yet.
    private(set) var pendingActionCount = 0
    /// A short message over the window (for example, the server refused an action).
    private(set) var notice: String?

    /// Drafts that are not on the server yet and outgoing messages.
    private(set) var localDrafts: [DraftItem] = []
    /// The banner about the message just sent.
    private(set) var toast: OutgoingToast.State?
    /// The banner about the last action on messages.
    private(set) var actionToast: ActionToast.State?
    /// What ⌘Z takes back, the latest last. Stays after the banner is gone.
    private var undoable: [UndoableAction] = []
    /// Choosing a mailbox or labels in a popover.
    private(set) var picker: MailboxPicker?
    /// Waiting for the user to agree to delete something for good.
    var deletionQuestion: DeletionQuestion?
    /// A new folder or label, its new name, or its deletion.
    var mailboxQuestion: MailboxQuestion?
    /// Choosing until when to snooze, or when to remind, in a popover.
    var laterRequest: LaterRequest?
    /// Trash and Junk that are being emptied.
    private(set) var emptying: Set<MailboxID> = []
    /// Messages being dragged to the sidebar.
    let drag = MailDrag()

    private var tasks: [Task<Void, Never>] = []
    private var noticeTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var actionToastTask: Task<Void, Never>?
    private var readTask: Task<Void, Never>?
    private var isClosed = false

    /// - Parameter isSignedOut: there are no credentials, the engine works with `SignedOutBackend`.
    init(account: Account, name: MailboxName, store: Store, engine: SyncEngine, settings: MailboxSettings, preferences: PreferencesModel, isSignedOut: Bool = false,
         notifications: any NotificationCenterClient, hubspot: HubspotService? = nil, calendar: CalendarLink? = nil) {
        let email = account.email, accountID = account.id
        self.email = email
        self.name = name
        self.accountID = accountID
        kind = account.kind
        needsSignIn = isSignedOut
        self.settings = settings
        self.preferences = preferences
        senders = SendersModel(store: store, account: accountID)
        screening = ScreeningModel(store: store, engine: engine, account: accountID)
        schedule = ScheduleModel(store: store, account: accountID)
        splits = SplitsModel(store: store, account: accountID, owner: email)
        let remoteImages = RemoteImages(settings: settings, preferences: preferences)
        self.remoteImages = remoteImages
        self.calendar = calendar
        self.store = store
        self.engine = engine
        capabilities = engine.capabilities
        sidebar = SidebarModel(store: store, account: accountID)
        messageList = MessageListModel(store: store, engine: engine, account: accountID, owner: email, settings: settings)
        reader = ReaderModel(store: store, engine: engine, images: remoteImages, calendar: calendar)
        conversation = ConversationModel(store: store, engine: engine, images: remoteImages, calendar: calendar)
        directory = PeopleDirectory(store: store, account: accountID, owner: email)
        search = SearchModel(store: store, engine: engine, account: accountID, directory: directory, owner: email, settings: settings)
        composers = ComposeWindows(store: store, engine: engine, directory: directory, senders: senders, from: name, preferences: preferences)
        let hubspotModel = hubspot.map { HubspotModel(service: $0, owner: email, settings: settings) }
        self.hubspot = hubspotModel
        person = PersonPanelModel(store: store, hubspot: hubspotModel, settings: settings)
        notifier = MailNotifier(store: store, account: accountID, center: notifications)
        self.hubspot?.aliases = { [weak self] in self?.messageList.inbox.aliases ?? [] }
        self.hubspot?.onNotice = { [weak self] in self?.showNotice($0) }
        notifier.select = { [weak self] in await self?.worthNotifying($0) ?? [] }
        remoteImages.onChange = { [weak self] in self?.remoteImagesChanged() }
        search.containers = { [weak self] in self?.sidebar.searchContainers ?? [] }
        messageList.onConversationsChanged = { [weak self] in self?.listChanged(from: $0, returned: $1) }
        search.onResultsChanged = { [weak self] in self?.searchChanged(from: $0) }
        // Another list, where the rows mean something else.
        search.onActiveChanged = { [weak self] in self?.resetSelection() }
        directory.onChange = { [weak self] in self?.search.directoryChanged() }
        composers.onSent = { [weak self] id in self?.toast = .queued(id) }
        composers.onScheduled = { [weak self] in self?.messageScheduled(at: $0) }
        composers.archivesThread = { [weak self] in self?.leavingThread($0) ?? {} }
        senders.onProblem = { [weak self] in self?.showNotice($0) }
        conversation.onOpenFollowsEarlier = { [weak self] in self?.reader.followsEarlier = $0 }
        schedule.onReturned = { [weak self] _ in self?.splitsChanged() }
        splits.containers = { [weak self] in self?.sidebar.searchContainers ?? [] }
        splits.onChange = { [weak self] in self?.splitsChanged() }
        splits.onProblem = { [weak self] in self?.showNotice($0) }
        sidebar.onChange = { [weak self] in self?.splits.refresh() }
        messageList.updateTabs = { [weak self] in await self?.splits.update() }
        schedule.onLate = { [weak self] items in
            guard let self else { return }
            Task { await self.notifier.announceUnsent(self.preferences.value.mailNotifications ? items.map(\.subject) : []) }
        }
        // The message disappeared from the database (deleted for good on the server): close it.
        reader.onMessageGone = { [weak self] id in
            if self?.selectedMessageID == id { self?.selectedMessageID = nil }
        }
    }

    /// Tells mailboxes apart between launches, unlike the database id.
    var key: String { "\(kind):\(email.lowercased())" }

    /// Show what is already in the database and start synchronization.
    func start() {
        guard tasks.isEmpty, !isClosed else { return }
        sidebar.start()
        messageList.start()
        splits.start()
        directory.start()
        screening.start()
        senders.start(earlier: settings.string(.signature)) { [settings] in settings.remove(.signature) }
        hubspot?.start()
        notifier.start(newMail: engine.newMail())
        schedule.start()
        let returned = engine.returnedMail()
        tasks.append(Task { [weak self] in
            for await mail in returned {
                guard let self, !Task.isCancelled else { return }
                guard preferences.value.mailNotifications else { continue }
                for item in mail { await notifier.announceReturned(item.message, isNoReply: item.reason == .noReply) }
            }
        })
        let store = self.store, engine = self.engine, account = accountID

        tasks.append(Task { [weak self] in
            for await status in engine.statusUpdates() {
                guard let self, !Task.isCancelled else { return }
                let cameOnline = self.status.connection != .online && status.connection == .online
                self.status = status
                // The message did not open because there was no network: the network is back, so try again
                // ourselves.
                if cameOnline { self.search.retryIfFailed() }
                if cameOnline { self.hubspot?.retryIfFailed(); self.conversation.retry() }
                if cameOnline, case .failed(_, .offline) = self.reader.state { self.reader.retry() }
                switch status.connection {
                case .authenticationRequired: self.needsSignIn = true
                case .online: self.needsSignIn = false
                case .idle, .offline, .rateLimited: break
                }
            }
        })
        tasks.append(Task { [weak self] in
            // Inbox opens by itself as soon as it is known (at once if the database is not empty).
            do {
                for try await inbox in store.mailbox(of: account, role: .inbox).values {
                    guard let self, !Task.isCancelled else { return }
                    if let inbox {
                        if self.selectedMailboxID == nil, self.place == nil, !self.isShowingScreener { self.selectedMailboxID = inbox.id }
                        return
                    }
                }
            } catch {}
        })
        tasks.append(Task { [weak self] in
            do {
                for try await count in store.pendingActionCount(of: account).values {
                    guard let self, !Task.isCancelled else { return }
                    self.pendingActionCount = count
                }
            } catch {}
        })
        tasks.append(Task { [weak self] in
            do {
                for try await drafts in store.drafts(of: account).values {
                    guard let self, !Task.isCancelled else { return }
                    self.localDrafts = drafts
                    self.updateToast()
                }
            } catch {}
        })
        tasks.append(Task { [weak self] in
            // The server refused: the engine has already returned the message to its previous state, it only
            // remains to say so.
            do {
                for try await failed in store.failedActions(of: account).values {
                    guard let self, !Task.isCancelled else { return }
                    // Of many messages refused at once, one notice.
                    if let text = Self.failureText(failed) {
                        self.showNotice(text)
                        try? await store.dismissFailedActions(failed.map(\.id))
                    }
                }
            } catch {}
        })
        tasks.append(Task { [weak self] in
            do {
                try await engine.start()
            } catch {
                self?.showNotice("Couldn’t start syncing. \(ErrorText.describe(error))")
            }
        })
    }

    /// Takes the place of `previous` after signing in again: what was open stays open. Call before `start()`: the
    /// engine sends closed drafts to the server.
    /// - Parameter drafts: the messages that were being written.
    func resume(from previous: MailSession, drafts: [DraftID]) async {
        sidebar.expanded = previous.sidebar.expanded
        splits.resume(from: previous.splits)
        if let mailbox = previous.selectedMailboxID {
            selectedMailboxID = mailbox
        } else if previous.isShowingScreener {
            openScreener()
        } else if let place = previous.place {
            show(place)
        }
        selectedMessageID = previous.selectedMessageID
        toast = previous.toast
        undoable = previous.undoable
        for id in drafts {
            // It may have gone to the server meanwhile: then it is in Drafts.
            guard (try? await engine.openDraft(id)) != nil else { continue }
            _ = try? await composers.open(id)
        }
    }

    /// Check mail now (button, ⌘R).
    func refresh() {
        let engine = self.engine
        Task { try? await engine.refresh() }
    }

    var selectedMailboxTitle: String {
        if isShowingScreener { return "Screener" }
        return place?.title ?? selectedMailboxID.flatMap(sidebar.node(for:))?.title ?? Brand.name
    }

    var selectedMailboxRole: MailboxRole? {
        selectedMailboxID.flatMap(sidebar.node(for:))?.role
    }

    /// Shows the selected message in the reader. Commands about the message in the reader call it first: they may come right after
    /// a step of a walk, before the message is there.
    func showSelection() {
        passing?.cancel(); passing = nil
        // A walk may end where it began.
        if reader.header == nil || reader.header?.id != selectedMessageID {
            reader.show(selectedMessageID)
            conversation.show(reader.currentRow)
        }
        openConversationWasSeen()
    }

    /// Drawing every message on the way would hold up the walk, and nobody has seen them: they stay unread.
    private func showSelectionLater() {
        readTask?.cancel()
        passing?.cancel()
        passing = Task { [weak self] in
            try? await Task.sleep(for: Self.walkEnd)
            // In another mailbox's window nobody would see it. It is shown when the user is back.
            guard !Task.isCancelled, let self, isActive else { return }
            showSelection()
        }
    }

    /// The same for what is about the message in the reader, which may be one the user has left.
    func catchUpWithSelection() { if passing != nil { showSelection() } }

    /// The user has opened a conversation. When that makes it read is up to the settings.
    private func openConversationWasSeen() {
        // The reader still has the message where the walk began.
        if passing != nil { return showSelection() }
        returnedWasSeen()
        readTask?.cancel()
        // Looking at somebody in the Screener is not reading their mail: once allowed, it is new.
        guard !isShowingScreener else { return }
        switch preferences.value.markAsRead {
        case .opened: markOpenConversationRead()
        case .manually: break
        case .delayed:
            guard let id = selectedMessageID else { return }
            readTask = Task { [weak self] in
                try? await Task.sleep(for: AppPreferences.markAsReadDelay)
                guard let self, !Task.isCancelled, isActive, selectedMessageID == id, preferences.value.markAsRead == .delayed else { return }
                markOpenConversationRead()
            }
        }
    }

    /// A conversation that has come back is no longer news.
    private func returnedWasSeen() {
        guard isActive, let id = selectedMessageID, let row = row(for: id), let item = schedule.returnedItem(for: row), !item.isSeen else { return }
        let engine = self.engine
        if let message = item.message { notifier.removeReturned(message) }
        notifier.removeReturned(id)
        Task { try? await engine.markReturnedSeen([id]) }
    }

    /// The whole thread is on the screen, not only the selected message.
    private func markOpenConversationRead() {
        guard let id = selectedMessageID else { return }
        var unread = conversation.messages.filter { !$0.row.isRead && !$0.row.isDraft }.map(\.id)
        if let row = row(for: id), !row.isRead, !unread.contains(id) { unread.append(id) }
        if !unread.isEmpty { perform(.setRead(unread, true)) }
    }

    // MARK: - Navigation

    /// The order of rows on the screen: search results if search is active, otherwise the container's messages.
    var displayOrder: [MessageID] {
        if isShowingScreener { return screening.waiting.map(\.latest.id) }
        if search.isActive { return search.displayOrder }
        if let place { return schedule.items(in: place).compactMap(\.message) }
        return messageList.displayOrder
    }

    func row(for id: MessageID) -> MessageRow? {
        if let row = messageList.row(for: id) { return row }
        if let row = search.row(for: id) { return row }
        if let row = reader.currentRow, row.id == id { return row }
        return nil
    }

    /// The neighbouring message in display order (↑/↓, j/k). Without a selection, the first or the last one.
    func selectAdjacentMessage(_ offset: Int) {
        let order = displayOrder
        guard !order.isEmpty else { return }
        guard let current = selectedMessageID ?? cursorID, let index = order.firstIndex(of: shownID(of: current)) else {
            selectedMessageID = offset >= 0 ? order.first : order.last
            return
        }
        let next = min(max(index + offset, 0), order.count - 1)
        // The time of the press, not of its turn: a busy main thread must not make a walk look like separate steps, each of them drawn.
        let now = NSApp.currentEvent.flatMap { $0.type == .keyDown ? $0.timestamp : nil } ?? ProcessInfo.processInfo.systemUptime
        isWalking = lastStep.map { abs(now - $0) < Self.walkPace } ?? false
        lastStep = now
        selectedMessageID = order[next]
        isWalking = false
        if next == order.count - 1, !search.isActive, messageList.loadsMoreByItself { messageList.loadMore() }
    }

    /// A click on a row. The conversation may be open already, and a new message has come to it since.
    func openConversation(_ id: MessageID) {
        if selectedMessageID == id { openConversationWasSeen() } else { selectedMessageID = id }
    }

    /// The row on the screen that stands for the message: a thread is one row.
    private func shownID(of id: MessageID) -> MessageID {
        search.isActive ? id : messageList.rowID(for: id) ?? id
    }

    /// What an action on this message is about: in the list, all messages of its thread in this container.
    private func conversationRows(of id: MessageID) -> [MessageRow] {
        guard !search.isActive, let mailbox = selectedMailboxID, let listed = messageList.conversation(of: id) else {
            return row(for: id).map { [$0] } ?? []
        }
        // The list may not have been scrolled to the oldest ones.
        guard case let .thread(thread) = listed.id,
              let all = try? store.messages(inThread: thread, mailbox: mailbox).fetchNow(), !all.isEmpty else { return listed.messages }
        return all
    }

    /// - Parameter areWhole: `ids` already has all messages of the conversations.
    func wholeConversations(_ ids: [MessageID], areWhole: Bool = false) -> [MessageID] {
        if areWhole { return ids }
        var seen = Set<MessageID>()
        return ids.flatMap { id in [id] + conversationRows(of: id).map(\.id) }.filter { seen.insert($0).inserted }
    }

    /// The message with the marks of its whole conversation, as the list shows it.
    func listedRow(_ row: MessageRow) -> MessageRow {
        guard !search.isActive, let listed = messageList.conversation(of: row.id)?.row else { return row }
        var row = row
        row.isRead = listed.isRead; row.isFlagged = listed.isFlagged
        return row
    }

    func openInbox() {
        search.clear()
        if let inbox = sidebar.roleNodes.first(where: { $0.role == .inbox })?.id { selectedMailboxID = inbox }
    }

    /// Open a message from a notification: the list may not have it yet, or may no longer have it.
    func openFromInbox(_ id: MessageID) {
        openInbox()
        let store = self.store
        Task {
            guard let row = try? await store.rows([id]).fetch().first else {
                return showNotice("This message is no longer in the mailbox.")
            }
            guard !isClosed else { return }
            if splits.isDivided {
                // The message may have come a moment ago.
                await splits.update()
                selectSplit(splits.place(of: [id]))
            }
            // Selecting marks the message read only if the list knows it.
            let isOpen = selectedMessageID == id, selectionMarksRead = !isOpen && self.row(for: id) != nil
            selectedMessageID = id
            if preferences.value.markAsRead != .opened {
                if isOpen { openConversationWasSeen() }
            } else if !row.isRead, !selectionMarksRead {
                perform(.setRead([id], true))
            }
        }
    }

    /// Close the message, or drop the selection if there is one.
    func closeMessage() {
        if hasSelection { return clearSelection() }
        selectedMessageID = nil
        resetSelection()
    }

    func focus(_ field: ListFocus) { focusRequest = (field, focusRequest.number + 1) }

    // MARK: - Composing

    func compose() {
        openComposer { try await $0.createDraft(signed: true) }
    }

    func compose(to address: EmailAddress) {
        openComposer { try await $0.createDraft(DraftContent(to: [address]), signed: true) }
    }

    /// A `mailto:` link: from a message or from another app.
    func compose(_ link: MailtoURL) {
        func addresses(_ list: [ParsedAddress]) -> [EmailAddress] { list.map { EmailAddress(name: $0.name, email: $0.email) } }
        var content = DraftContent(to: addresses(link.to), cc: addresses(link.cc), bcc: addresses(link.bcc), subject: link.subject)
        // The engine puts the signature under the text of the link, if there is any.
        content.html = link.html ?? ""
        openComposer { [content] in try await $0.createDraft(content, signed: true, underText: true) }
    }

    /// Reply to the open message or forward it. The draft opens for editing.
    func reply(_ kind: ReplyKind) {
        catchUpWithSelection()
        guard let row = reader.currentRow ?? selectedMessageID.flatMap(row(for:)) else { return }
        let signed = preferences.value.signsReplies
        openComposer { try await row.isDraft ? $0.editDraft(row.id) : $0.createDraft(kind, to: row.id, signed: signed) }
    }

    /// Reply to a message that is not necessarily open.
    func reply(_ kind: ReplyKind, to id: MessageID) {
        let signed = preferences.value.signsReplies
        openComposer { try await $0.createDraft(kind, to: id, signed: signed) }
    }

    /// R replies the way the user has chosen, A the other way.
    func replyKey(for kind: ReplyKind) -> String {
        switch kind {
        case .reply: preferences.value.replyKey == .sender ? "R" : "A"
        case .replyAll: preferences.value.replyKey == .sender ? "A" : "R"
        case .forward: "F"
        }
    }

    /// Edit a draft that is not necessarily open.
    func editDraft(_ id: MessageID) {
        openComposer { try await $0.editDraft(id) }
    }

    /// Written by the user, from any of their addresses.
    func isOwn(_ address: EmailAddress?) -> Bool {
        guard let key = address?.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return key == email.lowercased() || messageList.inbox.aliases.contains(key)
    }

    /// Answers the invitation of the open message.
    /// - Returns: false if there is nothing to answer.
    private func answerInvitation(_ response: AttendeeResponse) -> Bool {
        catchUpWithSelection()
        guard reader.invitation.state(isOwn: { isOwn($0) }) == .canAnswer else { return false }
        reader.invitation.respond(response)
        return true
    }

    // MARK: - An event from a message

    /// Whether an event can be made from the open message.
    enum EventCommand: Equatable {
        case available
        /// The message brings an event of its own.
        case hasInvitation
        /// There is nothing to make it from, or nowhere to put it; the text is for the user.
        case unavailable(String)
    }

    var eventCommand: EventCommand {
        guard reader.header != nil else { return .unavailable("Open a message to create an event from it.") }
        if reader.invitation.invitation != nil { return .hasInvitation }
        guard calendar?.canCreateEvent == true else {
            return .unavailable("There is no calendar to add events to. Calendars come with a Google account.")
        }
        return .available
    }

    /// "Create Event…": opens the editor in the calendar section, filled in from the open message.
    func createEvent() {
        catchUpWithSelection()
        switch eventCommand {
        case .available:
            if let header = reader.header { calendar?.createEvent(about: header, own: [email] + messageList.inbox.aliases) }
        case .hasInvitation: showNotice("This message already has an event: see the invitation in it.")
        case let .unavailable(reason): showNotice(reason)
        }
    }

    func openLocalDraft(_ id: DraftID) {
        openComposer { try await $0.openDraft(id); return id }
    }

    /// What to ask before an action on a message that is not on the server yet. The answer is final.
    enum DraftQuestion: Equatable {
        case sendAgain(DraftID), discard(DraftID)
        /// A message that waits for its time.
        case discardScheduled(DraftID)
    }
    var draftQuestion: DraftQuestion?

    /// Sends a message that may have been sent already. The user has agreed that the recipient may get it twice.
    func sendAgain(_ id: DraftID) {
        savingProblems[id] = nil
        resolveDraft {
            let deadline = try await $0.engine.sendAgain(id, undoDelay: $0.preferences.undoSendDelay)
            $0.toast = .queued(id)
            $0.hideToast(after: max(deadline.timeIntervalSinceNow, 0) + 1.5)
        }
    }

    /// The message is on its way and can still be taken back.
    func messageQueued(_ id: DraftID) { toast = .queued(id) }

    /// Messages being marked as sent: the server may have to save the whole message to Sent first.
    private(set) var savingToSent: Set<DraftID> = []
    /// Why the last attempt to do that failed. The message stays where it was.
    private(set) var savingProblems: [DraftID: String] = [:]

    /// The user knows that the message did go out.
    func markAsSent(_ id: DraftID) {
        guard !isClosed, savingToSent.insert(id).inserted else { return }
        savingProblems[id] = nil
        Task {
            defer { savingToSent.remove(id) }
            do {
                if try await !engine.markAsSent(id) { showNotice("This message is no longer waiting for your decision.") }
            } catch is CancellationError {
                return
            } catch {
                savingProblems[id] = ErrorText.describe(error)
            }
        }
    }

    func discardLocalDraft(_ id: DraftID) {
        resolveDraft { try await $0.engine.discardDraft(id) }
    }

    func resolveDraft(_ action: @escaping @MainActor (MailSession) async throws -> Void) {
        guard !isClosed else { return }
        Task {
            do { try await action(self) } catch { showNotice(ErrorText.describe(error)) }
        }
    }

    func undoSend(_ id: DraftID) {
        toast = nil
        Task {
            do {
                if try await engine.undoSend(id) {
                    try await composers.open(id)
                } else {
                    showNotice("It’s too late to undo: the message is already being sent.")
                }
            } catch {
                showNotice(ErrorText.describe(error))
            }
        }
    }

    private func openComposer(_ make: @escaping @Sendable (SyncEngine) async throws -> DraftID) {
        guard !isClosed else { return }
        let engine = self.engine
        Task {
            do {
                // Opening takes it out of the schedule.
                let scheduled = Set(schedule.sends.compactMap(\.draft))
                let id = try await make(engine)
                guard !isClosed else { return }
                let wasScheduled = scheduled.contains(id)
                try await composers.open(id)
                if wasScheduled { showNotice("The message is a draft again and won’t be sent by itself.") }
            } catch {
                showNotice("Couldn’t open the message. \(ErrorText.describe(error))")
            }
        }
    }

    /// What to show above the list: unsent messages always, the rest in the drafts folder.
    var visibleLocalDrafts: [DraftItem] {
        localDrafts.filter { draft in
            guard !draft.isOpen, !schedule.isScheduled(draft.id) else { return false }
            if case .failed = draft.state { return true }
            return selectedMailboxRole == .drafts
        }
    }

    /// How many messages are waiting to be sent.
    var outgoingCount: Int {
        localDrafts.count { [.sending, .checking].contains($0.state) || { if case .queued = $0 { true } else { false } }($0.state) }
    }

    private func updateToast() {
        let id: DraftID
        switch toast {
        case let .queued(queued): id = queued
        case let .sending(sending): id = sending
        case .sent, nil: return
        }
        let draft = localDrafts.first { $0.id == id }
        switch draft?.state {
        case nil:
            // The row is gone: the message was sent.
            toast = .sent
            hideToast(after: 3)
        case let .queued(at):
            // The time is up but the message was not sent (no network): from now on the status line tells about
            // it.
            toast = .queued(id)
            hideToast(after: max(at.timeIntervalSinceNow, 0) + 1.5)
        case .sending:
            // However long it takes: the banner stays until the message is sent.
            toastTask?.cancel()
            toast = .sending(id)
        case .checking, .failed, .editing: toast = nil
        }
    }

    private func hideToast(after seconds: Double) {
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { toast = nil }
        }
    }

    // MARK: - Smart Inbox

    /// nil gives the decision back to the rules.
    func setImportant(_ id: MessageID, _ isImportant: Bool?) {
        messageList.reveal(isImportant == true ? [.important] : [.people, .notifications, .newsletters, .seen])
        // Giving the decision back means every decision in the conversation.
        let ids = isImportant == nil ? messageList.conversation(of: id)?.messages.map(\.id) ?? [id] : [id]
        savePreference { store in for id in ids { try await store.setImportance(isImportant, of: id) } }
    }

    func setVIP(_ address: EmailAddress, _ isVIP: Bool) {
        if isVIP { messageList.reveal([.important]) }
        let account = accountID
        savePreference { try await $0.setVIP(address.email, isVIP, account: account) }
    }

    func setInboxMode(_ mode: InboxState.Mode) {
        let account = accountID
        savePreference { try await $0.setInboxMode(mode, account: account) }
    }

    func isVIP(_ address: EmailAddress) -> Bool {
        messageList.inbox.vips.contains(address.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Any of the user's addresses, not only the mailbox address.
    func isOwn(_ address: EmailAddress) -> Bool {
        let key = address.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return key == email.lowercased() || messageList.inbox.aliases.contains(key)
    }

    func savePreference(_ write: @escaping @Sendable (Store) async throws -> Void) {
        guard !isClosed else { return }
        let store = self.store
        Task {
            do { try await write(store) } catch { showNotice(ErrorText.describe(error)) }
        }
    }

    // MARK: - Message actions
    // A row of the list is a conversation, so they apply to all its messages there.

    /// Flags the message, or removes every flag in the conversation.
    func toggleFlagged(_ id: MessageID) {
        let flagged = conversationRows(of: id).filter(\.isFlagged).map(\.id)
        perform(.setFlagged(flagged.isEmpty ? [id] : flagged, flagged.isEmpty))
    }

    /// Marks the whole conversation read, or only this message unread.
    func toggleRead(_ id: MessageID) {
        readTask?.cancel()
        let unread = conversationRows(of: id).filter { !$0.isRead }.map(\.id)
        perform(.setRead(unread.isEmpty ? [id] : unread, !unread.isEmpty))
    }

    func setRead(_ ids: [MessageID], _ isRead: Bool) {
        perform(.setRead(ids, isRead))
    }

    /// Remove from Inbox. If the message is open, the selection moves as the settings say.
    /// - Parameter conversations: here and below, how many there are, if `ids` already has all their messages.
    func archive(_ ids: [MessageID], conversations: Int? = nil) {
        // Here only because nobody has replied: there is nothing to archive, the sent message stays in Sent.
        let (reminders, others) = splitReminders(ids)
        let count = conversations ?? ids.count, ids = wholeConversations(others, areWhole: conversations != nil)
        // With labels, archiving removes the message only from Inbox: in another list it stays in place, and so
        // does the selection.
        let leavesList = !search.isActive && (capabilities.containerKind == .folders || selectedMailboxRole == .inbox)
        if leavesList { moveSelection(awayFrom: reminders + ids) }
        guard !reminders.isEmpty else { return perform(.archive(ids), undoTitle: "Archive", done: phrase(count, "archived")) }
        // Still one step to undo.
        run(undoTitle: "Archive", done: phrase(count, "archived")) { engine in
            guard !ids.isEmpty else { return try await engine.dismissReturned(reminders) }
            let archived = try await engine.perform(.archive(ids))
            return archived + (try await engine.dismissReturned(reminders))
        }
    }

    /// The rows of Inbox whose messages are not in it, and the rest.
    func splitReminders(_ ids: [MessageID]) -> (reminders: [MessageID], others: [MessageID]) {
        guard !search.isActive, selectedMailboxRole == .inbox else { return ([], ids) }
        let reminders = Set(ids.filter { row(for: $0).map(schedule.isOnlyReminder) ?? false })
        return reminders.isEmpty ? ([], ids) : (ids.filter(reminders.contains), ids.filter { !reminders.contains($0) })
    }

    func trash(_ ids: [MessageID], conversations: Int? = nil) {
        let count = conversations ?? ids.count, ids = wholeConversations(ids, areWhole: conversations != nil)
        moveSelection(awayFrom: ids)
        perform(.trash(ids), undoTitle: "Move to Trash", done: phrase(count, "moved to Trash"))
    }

    /// Spam: to Junk, where the server learns from it.
    func markJunk(_ ids: [MessageID], conversations: Int? = nil) {
        let count = conversations ?? ids.count, ids = wholeConversations(ids, areWhole: conversations != nil)
        moveSelection(awayFrom: ids)
        perform(.markJunk(ids), undoTitle: "Mark as Spam", done: phrase(count, "marked as spam"))
    }

    /// "Not Spam", and out of Trash.
    func moveToInbox(_ ids: [MessageID], conversations: Int? = nil) {
        let count = conversations ?? ids.count, ids = wholeConversations(ids, areWhole: conversations != nil)
        moveSelection(awayFrom: ids)
        perform(.moveToInbox(ids), undoTitle: "Move to Inbox", done: phrase(count, "moved to Inbox"))
    }

    func move(_ ids: [MessageID], to mailbox: MailboxID, conversations: Int? = nil) {
        let count = conversations ?? ids.count, ids = wholeConversations(ids, areWhole: conversations != nil)
        let target = sidebar.node(for: mailbox)
        let current = search.isActive ? nil : selectedMailboxID.flatMap(sidebar.node(for:))
        // With labels these lists do not depend on where the message is, unless it is thrown away.
        let stays = capabilities.containerKind == .labels && [.all, .sent, .flagged].contains(current?.role)
            && target?.role != .trash && target?.role != .junk
        if !stays { moveSelection(awayFrom: ids) }
        // Out of the list of a label: the label is taken off.
        let source = current.flatMap { $0.role == nil && $0.kind == .labels ? $0.id : nil }
        perform(.move(ids, to: mailbox, from: source), undoTitle: "Move",
                done: phrase(count, "moved to \(target?.title ?? "another mailbox")"))
    }

    func changeLabels(_ ids: [MessageID], add: [MailboxID], remove: [MailboxID], conversations: Int? = nil) {
        let count = conversations ?? ids.count, ids = wholeConversations(ids, areWhole: conversations != nil)
        if !search.isActive, let current = selectedMailboxID, remove.contains(current) { moveSelection(awayFrom: ids) }
        let titles = (add.isEmpty ? remove : add).compactMap { sidebar.node(for: $0)?.title }
        let done = switch (titles.count, add.isEmpty, remove.isEmpty) {
        case (1, false, true): phrase(count, "labeled \(titles[0])")
        case (1, true, false): phrase(count, "no longer labeled \(titles[0])")
        default: "Labels changed"
        }
        perform(.changeLabels(ids, add: add, remove: remove), undoTitle: "Label Change", done: done)
    }

    /// A search finds messages, a mailbox lists conversations.
    func phrase(_ count: Int, _ what: String) -> String {
        let noun = search.isActive ? "message" : "conversation"
        return count == 1 ? "\(noun.capitalized) \(what)" : "\(count) \(noun)s \(what)"
    }

    // MARK: Deleting for good

    /// Asks first: there is no way back.
    func askToDeletePermanently(_ ids: [MessageID], conversations: Int? = nil) {
        deletionQuestion = .messages(wholeConversations(ids, areWhole: conversations != nil), conversations: conversations ?? ids.count)
    }

    func canEmpty(_ node: MailboxNode) -> Bool {
        capabilities.deletesPermanently && (node.role == .trash || node.role == .junk)
    }

    func askToEmpty(_ node: MailboxNode) {
        if canEmpty(node), !emptying.contains(node.id) { deletionQuestion = .empty(node.id, title: node.title) }
    }

    /// The user has agreed.
    func confirmDeletion(_ question: DeletionQuestion) {
        deletionQuestion = nil
        switch question {
        case let .messages(ids, _):
            moveSelection(awayFrom: ids)
            perform(.deletePermanently(ids))
        case let .empty(id, title):
            guard !isClosed, emptying.insert(id).inserted else { return }
            if selectedMailboxID == id, !search.isActive { selectedMessageID = nil }
            let engine = self.engine
            Task {
                defer { emptying.remove(id) }
                do {
                    try await engine.emptyMailbox(id)
                    showActionToast("\(title) emptied", canUndo: false)
                } catch is CancellationError {
                    return
                } catch {
                    showNotice("Couldn’t empty \(title). \(ErrorText.describe(error))")
                }
            }
        }
    }

    // MARK: Choosing a mailbox

    /// Opens the popover: where to move the conversations, or which labels they have.
    func pickMailbox(_ kind: MailboxPicker.Kind, for ids: [MessageID], conversations: Int? = nil, at anchor: MailboxPicker.Anchor) {
        guard !isClosed, !ids.isEmpty else { return }
        picker = MailboxPicker(kind: kind, anchor: anchor, messages: wholeConversations(ids, areWhole: conversations != nil),
                               conversations: conversations ?? ids.count, session: self)
    }

    func closePicker() { picker = nil }

    /// Where messages can be put by hand. Sent and Drafts belong to the server, and the rest follow from other things.
    private func isDestination(_ node: MailboxNode) -> Bool {
        // Without a time a conversation would stay there for good.
        if node.id == sidebar.snoozedID { return false }
        return switch node.role {
        case .inbox, .archive, .junk, .trash, nil: true
        case .flagged, .drafts, .sent, .all: false
        }
    }

    func canDrop(on id: MailboxID) -> Bool {
        guard let node = sidebar.node(for: id), search.isActive || id != selectedMailboxID else { return false }
        return isDestination(node)
    }

    func pickerItems(_ kind: MailboxPicker.Kind) -> [MailboxPicker.Item] {
        var items: [MailboxPicker.Item] = []
        if kind == .move {
            items = sidebar.roleNodes.filter { canDrop(on: $0.id) }.map { .init(node: $0, path: $0.title) }
        }
        func add(_ nodes: [MailboxNode], under parent: String) {
            for node in nodes {
                let path = parent + node.title
                if kind == .labels || canDrop(on: node.id) { items.append(.init(node: node, path: path)) }
                add(node.children ?? [], under: path + " / ")
            }
        }
        add(sidebar.userNodes, under: "")
        return items
    }

    // MARK: Undo

    var lastUndoTitle: String? { undoable.last?.title }

    /// Takes back the last action that had a banner, on however many messages it was.
    func undoLastAction() {
        guard !isClosed, let last = undoable.popLast() else { return }
        let engine = self.engine
        Task {
            do {
                try await engine.undo(last.undo)
                showActionToast("Undone", canUndo: false)
            } catch is CancellationError {
                return
            } catch {
                showNotice(ErrorText.describe(error))
            }
        }
    }

    func showActionToast(_ text: String, canUndo: Bool) {
        actionToast = .init(id: (actionToast?.id ?? 0) + 1, text: text, canUndo: canUndo)
        actionToastTask?.cancel()
        actionToastTask = Task {
            try? await Task.sleep(for: canUndo ? Self.undoToastTime : .seconds(2.5))
            if !Task.isCancelled { actionToast = nil }
        }
    }

    private static let undoToastTime: Duration = .seconds(7)
    private static let undoLimit = 20

    // MARK: The selected conversations, or the open one

    /// What can be done with them; nil if nothing is selected.
    var openActions: RowActions? {
        if hasSelection { return RowActions(session: self) }
        guard let id = selectedMessageID else { return nil }
        if let header = reader.header, header.id == id { return RowActions(session: self, header: header) }
        return RowActions(session: self)
    }

    /// With the marks of the whole conversation.
    var selectedRow: MessageRow? { selectedMessageID.flatMap(row(for:)).map(listedRow) }

    /// An action on the selected message (shortcuts, menu). Does nothing where the action makes no sense.
    func archiveSelected() {
        if openActions?.canArchive == true, let targets = selectedTargets { archive(targets.messages, conversations: targets.conversations) }
    }

    /// In Trash the same key deletes for good.
    func trashSelected() {
        guard let targets = selectedTargets, let actions = openActions else { return }
        if actions.canTrash {
            trash(targets.messages, conversations: targets.conversations)
        } else if actions.canDeletePermanently {
            askToDeletePermanently(targets.messages, conversations: targets.conversations)
        } else {
            showNotice("This account doesn’t let apps delete messages permanently. The mail service empties Trash itself.")
        }
    }

    func toggleJunkSelected() {
        guard let targets = selectedTargets, let actions = openActions else { return }
        if actions.isJunk {
            moveToInbox(targets.messages, conversations: targets.conversations)
        } else if actions.canMarkJunk {
            markJunk(targets.messages, conversations: targets.conversations)
        }
    }

    func restoreSelected() {
        if openActions?.canRestore == true, let targets = selectedTargets { moveToInbox(targets.messages, conversations: targets.conversations) }
    }

    func pickMailboxForSelected(_ kind: MailboxPicker.Kind) {
        guard let actions = openActions, kind == .move ? actions.canMove : actions.canLabel, let targets = selectedTargets else { return }
        pickMailbox(kind, for: targets.messages, conversations: targets.conversations, at: .toolbar)
    }

    /// Of a mixed selection, first all get the flag, then all lose it.
    func toggleFlaggedSelected() {
        if hasSelection { setFlaggedPicked(marks.hasUnflagged) } else if let id = selectedMessageID { toggleFlagged(id) }
    }

    /// Of a mixed selection, first all become read, then all unread.
    func toggleReadSelected() {
        if hasSelection { setReadPicked(marks.hasUnread) } else if let id = selectedMessageID { toggleRead(id) }
    }

    /// M: "maybe" to the invitation of the open message, otherwise mutes.
    /// - Returns: false if there is nothing to answer.
    func maybeOrMute() -> Bool {
        catchUpWithSelection()
        if !hasSelection, reader.invitation.invitation != nil { return answerInvitation(.tentative) }
        toggleMuteSelected()
        return true
    }

    /// Hands the intent to the engine: the database changes at once, the action goes to the server from the
    /// queue (later if there is no network).
    /// - Parameters:
    ///   - undoTitle: the name of the action in "Undo …".
    ///   - done: the text of the banner with "Undo". It appears only if there is something to undo.
    func perform(_ intent: ZestEngine.MailIntent, undoTitle: String = "", done: String? = nil) {
        run(undoTitle: undoTitle, done: done) { try await $0.perform(intent) }
    }

    /// The same for an action of the engine that is not a `MailIntent`.
    func run(undoTitle: String, done: String?, _ action: @escaping @Sendable (SyncEngine) async throws -> MailUndo) {
        guard !isClosed else { return }
        let engine = self.engine
        Task {
            do {
                let undo = try await action(engine)
                guard let done, !undo.isEmpty else { return }
                undoable = undoable.suffix(Self.undoLimit - 1) + [UndoableAction(title: undoTitle, undo: undo)]
                showActionToast(done, canUndo: true)
            } catch is CancellationError {
                return
            } catch {
                showNotice(ErrorText.describe(error))
            }
        }
    }

    /// The message is about to leave the list: open what the settings say instead.
    func moveSelection(awayFrom ids: [MessageID]) {
        if leaveSelection(with: ids) { return }
        guard let current = selectedMessageID, ids.contains(current) else { return }
        // Selecting marks as read, and nobody sees the neighbour while another mailbox is on the screen.
        guard isActive else {
            selectedMessageID = nil
            return
        }
        let order = displayOrder
        guard let index = order.firstIndex(of: shownID(of: current)) else {
            selectedMessageID = nil
            return
        }
        selectedMessageID = preferences.value.afterRemoval.successor(of: index, in: order, leaving: Set(ids))
    }

    /// A reply is about to go out and archive its conversation, which the engine does together with sending.
    /// - Returns: to be called when it has: opens what the settings say, if the conversation is still open.
    private func leavingThread(_ thread: ThreadID) -> () -> Void {
        guard isActive, !search.isActive, selectedMailboxRole == .inbox, let current = selectedMessageID,
              row(for: current)?.threadID == thread, let shown = messageList.rowID(for: current),
              let index = displayOrder.firstIndex(of: shown) else { return {} }
        let next = preferences.value.afterRemoval.successor(of: index, in: displayOrder, leaving: [shown])
        return { [weak self] in
            if self?.selectedMessageID == current { self?.selectedMessageID = next }
        }
    }

    private static func failureText(_ items: [ActionItem]) -> String? {
        guard let item = items.last else { return nil }
        let what = switch item.action {
        case .setRead(true): "mark as read"
        case .setRead(false): "mark as unread"
        case .setFlagged(true): "flag"
        case .setFlagged(false): "unflag"
        case .archive: "archive"
        case .trash: "move to Trash"
        case .move: "move"
        case .addLabel: "label"
        case .removeLabel: "remove the label from"
        case .relabel: "change the labels of"
        case .deletePermanently: "delete"
        }
        let subject = items.count > 1 ? "\(items.count) messages" : item.messageSubject.isEmpty ? "the message" : "“\(item.messageSubject)”"
        let reason = item.failure?.message ?? ""
        return "Couldn’t \(what) \(subject). \(reason)"
    }

    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        // In a mailbox that is not on the screen the message waits for the user to come back.
        if isActive { hideNoticeLater() }
    }

    private func hideNoticeLater() {
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    // MARK: - Settings

    /// The settings shared by all mailboxes have changed.
    func preferencesChanged(from old: AppPreferences) {
        if preferences.value.lateSendLimit != old.lateSendLimit {
            let engine = self.engine, limit = preferences.value.lateSendInterval
            Task { await engine.setLateSendLimit(limit) }
        }
        if preferences.value.showsRemoteImages != old.showsRemoteImages { remoteImagesChanged() }
    }

    private func remoteImagesChanged() {
        reader.remoteImagesChanged()
        conversation.remoteImagesChanged()
    }

    /// Which of the new messages the user wants to hear about. Asked for every batch, so a change applies at once.
    private func worthNotifying(_ rows: [MessageRow]) async -> [MessageRow] {
        let policy = try? await store.mailPolicy(of: accountID).fetch()
        let choice = NotificationChoice(isOn: preferences.value.mailNotifications, onlyImportant: preferences.value.importantNotificationsOnly,
                                        senders: policy?.notifications ?? .init())
        let verdicts = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, choice.verdict(on: $0.from.first)) })
        let silenced = await splits.silenced(rows.map(\.id))
        // A decision about the sender is more particular than one about the split.
        let rows = rows.filter { row in
            verdicts[row.id] != .no && (!silenced.contains(row.id) || row.from.first.flatMap { choice.senders($0.email) }?.value == .always)
        }
        guard verdicts.values.contains(.ifImportant) else { return rows }
        // From the database: the list may show another mailbox, or not know the new messages yet.
        guard let state = try? await store.inboxState(of: accountID).fetch() else { return rows }
        let classifier = InboxClassifier(owner: email, state: state)
        let inbox = (try? await store.mailbox(of: accountID, role: .inbox).fetch()) ?? nil
        var important: [MessageRow] = []
        for row in rows {
            if verdicts[row.id] == .yes { important.append(row); continue }
            var messages = [row]
            // As in the list, the whole conversation counts.
            if let inbox, let thread = row.threadID,
               let all = try? await store.messages(inThread: thread, mailbox: inbox.id).fetch(), !all.isEmpty { messages = all }
            guard let conversation = ListConversation.group(messages).first else { continue }
            // Mail from people the user knows counts too, though in the list it is among the others from people.
            if classifier.classify(conversation).reason != nil { important.append(row) }
        }
        return important
    }

    // MARK: - System

    /// The Mac woke up or the network came back: a reason to check with the server without waiting for the poll.
    func networkBecameAvailable() {
        let engine = self.engine
        Task { await engine.networkBecameAvailable() }
    }

    /// The clock or the time zone has changed, or it is another day.
    func clockChanged() {
        splits.refresh()
        let engine = self.engine
        Task { await engine.clockChanged() }
    }

    /// The mailbox is in front of the user: the summary of its new messages has done its job.
    func wasLookedAt() { notifier.removeSummary() }

    /// The mailbox is being signed out of. Call after `shutdown()`.
    func removeNotifications() async { await notifier.removeAll() }

    /// A key press in some window of the app. The keys act on the mailbox in the main window only.
    func handleKey(_ event: NSEvent) -> Bool {
        guard let window = event.window, window.isKeyWindow, window.isMailWindow else { return false }
        return handleKey(event, in: window)
    }

    func handleKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard !isClosed, window.attachedSheet == nil else { return false }
        // ⌫ in an empty search field removes the person filter. The field itself does not report this key.
        if event.keyCode == 51, search.isFieldFocused, search.query.isEmpty, search.person != nil {
            search.removePerson()
            return true
        }
        guard !(window.firstResponder is NSText) else { return false }
        // In the text of a message these select the text.
        let isInText = window.firstResponder?.isInWebView == true
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (event.keyCode, modifiers) {
        case (38, []): moveCursor(1)                       // J
        case (40, []): moveCursor(-1)                      // K
        case (7, []) where !event.isARepeat: toggleSelectionAtCursor()   // X
        case (53, []) where hasSelection: clearSelection()               // Esc
        case (0, .command) where !isInText: selectAllRows()              // ⌘A
        case (125, .shift) where !isInText: extendSelection(by: 1)       // ⇧↓
        case (126, .shift) where !isInText: extendSelection(by: -1)      // ⇧↑
        case (14, []) where !event.isARepeat: archiveSelected()        // E
        case (1, []) where !event.isARepeat: toggleFlaggedSelected()   // S
        case (32, []) where !event.isARepeat: toggleReadSelected()     // U
        case (8, []) where !event.isARepeat: compose()                 // C
        case (15, []) where !event.isARepeat: reply(replyKey(for: .reply) == "R" ? .reply : .replyAll)   // R
        case (0, []) where !event.isARepeat: reply(replyKey(for: .reply) == "A" ? .reply : .replyAll)    // A
        case (3, []) where !event.isARepeat: reply(.forward)           // F
        case (16, []) where !event.isARepeat: return answerInvitation(.accepted)    // Y
        case (46, []) where !event.isARepeat:                          // M
            return maybeOrMute()
        case (45, []) where !event.isARepeat: return answerInvitation(.declined)    // N
        case (18, .shift) where !event.isARepeat: toggleJunkSelected()               // !
        case (9, []) where !event.isARepeat: pickMailboxForSelected(.move)           // V
        case (4, []) where !event.isARepeat: pickLaterForSelected()                  // H
        case (37, []) where !event.isARepeat: pickMailboxForSelected(.labels)        // L
        // In the text of a message Tab goes from link to link.
        case (48, []) where !isInText: return selectAdjacentSplit(1)     // Tab
        case (48, .shift) where !isInText: return selectAdjacentSplit(-1)
        case (48, .control): return selectAdjacentSplit(1)
        case (48, [.control, .shift]): return selectAdjacentSplit(-1)
        case (6, .command) where !event.isARepeat && !undoable.isEmpty: undoLastAction()   // ⌘Z
        case (4, .shift) where !event.isARepeat && hubspot?.isOffered == true: hubspot?.toggle()  // ⇧H
        case (35, .shift) where !event.isARepeat: person.toggle()      // ⇧P
        case (20, .shift) where !event.isARepeat,                      // #
             (51, []) where !event.isARepeat,                          // ⌫
             (117, []) where !event.isARepeat:                         // ⌦
            trashSelected()
        default: return false
        }
        return true
    }

    // MARK: - Termination

    /// Before quitting: save open messages and let outgoing ones go, but no longer than `timeout`. What did not
    /// make it will go at the next launch.
    func finishOutgoing(timeout: Duration) async {
        await composers.closeAll()
        let engine = self.engine
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await engine.flushDrafts() }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Stop the session's observations. `shutdown()` stops the engine.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        for task in tasks { task.cancel() }
        tasks = []
        noticeTask?.cancel()
        toastTask?.cancel()
        actionToastTask?.cancel()
        readTask?.cancel()
        passing?.cancel()
        notifier.stop()
        sidebar.cancel()
        messageList.cancel()
        reader.cancel()
        conversation.cancel()
        search.cancel()
        directory.cancel()
        senders.cancel()
        screening.cancel()
        splits.cancel()
        schedule.cancel()
        hubspot?.cancel()
    }

    /// A complete stop: after returning, the engine touches neither the server nor the database. Open messages
    /// are saved to drafts.
    func shutdown() async {
        await composers.closeAll()
        close()
        await engine.stop()
    }
}

private extension NSResponder {
    var isInWebView: Bool {
        var view = self as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }
}

extension NSWindow {
    /// The window with the columns. In the others (a message being written, the settings, a sheet) letters are not
    /// commands.
    var isMailWindow: Bool { identifier?.rawValue.hasPrefix("main") == true && sheetParent == nil }
}
