import AppKit
import ZestCore
import ZestDesktop
import ZestEngine
import ZestHubspot
import ZestMime
import ZestStore
import Foundation
import Observation

/// The top-level app state: the database, the open mailboxes and which of them is on the screen, adding mailboxes
/// and signing out.
///
/// Every mailbox has its own `MailSession`, and all of them synchronize all the time. What exists once per process
/// (keys, the network, the Dock badge, notifications) is here and is passed on to the sessions.
@Observable @MainActor
final class AppModel {
    enum Phase {
        /// Open the database and the saved mailboxes.
        case launching
        /// There are no mailboxes.
        case signedOut
        /// This mailbox is on the screen.
        case open(MailSession)
        /// The database could not be opened; the app cannot work.
        case failed(String)
    }

    /// What the main window shows.
    enum Section: String {
        case mail, calendar
    }

    var section: Section {
        didSet { environment.settings.set(section.rawValue, forKey: Self.sectionKey) }
    }
    /// What the settings window shows, also the next time it is opened.
    var settingsPane: SettingsPane {
        didSet { environment.settings.set(settingsPane.rawValue, forKey: Self.settingsPaneKey) }
    }
    /// The calendars of every account. nil until the database is open.
    private(set) var calendar: CalendarModel?
    /// The address book of every account. nil until the database is open.
    private(set) var contacts: ContactsModel?

    /// All mailboxes, in the order they were added.
    private(set) var sessions: [MailSession] = [] {
        didSet {
            updateNames()
            reminders?.setAccounts(Set(sessions.map(\.accountID)))
        }
    }
    private var activeID: AccountID?
    /// Grows after `activeID` has changed. SwiftUI hears of a change before it is made, and with a scroll waiting to be
    /// carried out it redraws right there: the window would read the old mailbox and stay with it.
    private var switchCount = 0
    /// Unread messages in the Inbox of every mailbox.
    private(set) var unreadCounts: [AccountID: Int] = [:]

    /// Adding a mailbox: shown by the sign-in screen, or by the sheet while there are mailboxes.
    let signIn: AccountSignIn
    /// The sheet with `signIn` is open.
    private(set) var isAddingAccount = false

    /// The "Inbox" section of the sidebar, with a row per mailbox, is folded. The same for all mailboxes.
    var isInboxSectionCollapsed: Bool {
        didSet { environment.settings.set(isInboxSectionCollapsed, forKey: Self.inboxCollapsedKey) }
    }

    let environment: AppEnvironment
    let loginItem: LoginItem
    let mailHandler: MailHandler
    let notificationAccess: NotificationAccess
    let preferences: PreferencesModel
    /// Brings the main window back, even if the user has closed it. Set by the window itself.
    var showMainWindow: () -> Void = {}
    /// Opens another window by its id. Set by the main window.
    @ObservationIgnored var showWindow: (String) -> Void = { _ in }
    @ObservationIgnored var openSettings: () -> Void = {}
    /// ⌘K.
    let palette: PaletteModel
    /// Opens a link outside the app. Replaceable for checks.
    @ObservationIgnored var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    private var hasLaunched = false
    private var failure: String?
    private var store: Store?
    private var started = false
    private let systemEvents = SystemEvents()
    /// Reminders of events, for all accounts together. nil until the database is open.
    @ObservationIgnored private var reminders: EventReminderNotifier?
    @ObservationIgnored private var countsTask: Task<Void, Never>?
    /// Mailboxes being signed out of.
    @ObservationIgnored private var leaving: Set<AccountID> = []
    /// Erasing the mailboxes that were signed out of. Signing in to the same address must come after it.
    @ObservationIgnored private var removal: Task<Void, Never>?
    /// A notification clicked before the mailboxes were open: the click may have launched the app.
    private var pendingResponse: NotificationResponse?
    /// A `mailto:` link that launched the app.
    private var pendingLinks: [MailtoURL] = []

    private static let activeMailboxKey = "app.activeMailbox"
    private static let inboxCollapsedKey = "sidebar.inboxCollapsed"
    private static let sectionKey = "app.section"
    private static let settingsPaneKey = "settings.pane"

    init(environment: AppEnvironment) {
        self.environment = environment
        isInboxSectionCollapsed = environment.settings.bool(forKey: Self.inboxCollapsedKey)
        section = environment.settings.string(forKey: Self.sectionKey).flatMap(Section.init) ?? .mail
        settingsPane = environment.settings.string(forKey: Self.settingsPaneKey).flatMap(SettingsPane.init) ?? .general
        palette = PaletteModel(settings: environment.settings)
        signIn = AccountSignIn(providers: environment.providers)
        loginItem = LoginItem(service: environment.loginItem)
        mailHandler = MailHandler(service: environment.mailHandler)
        notificationAccess = NotificationAccess(service: environment.notificationAccess)
        preferences = PreferencesModel(settings: environment.settings)
        palette.attach(self)
        preferences.onChange = { [weak self] in self?.preferencesChanged(from: $0) }
        (environment.notifications as? SystemNotifications)?.onResponse = { [weak self] in self?.respond(to: $0) }
        signIn.accept = { [weak self] in try await self?.signedIn(to: $0) }
        signIn.discard = { [weak self] in await self?.discard($0) }
        systemEvents.onKey = { [weak self] event in
            guard let self else { return false }
            // The message keys would act on a mailbox that is not on the screen.
            if section == .calendar { return calendar?.handleKey(event) ?? false }
            if calendar?.handleUndoKey(event) == true { return true }
            return session?.handleKey(event) ?? false
        }
        systemEvents.onConnection = { [weak self] in
            self?.sessions.forEach { $0.networkBecameAvailable() }
            self?.reminders?.look()
        }
        systemEvents.onClockChange = { [weak self] in self?.sessions.forEach { $0.clockChanged() } }
        systemEvents.onActivation = { [weak self] in
            self?.reminders?.look()
            self?.session?.wasLookedAt()
            self?.sessions.forEach { $0.refresh() }
            self?.calendar?.refresh()
            self?.contacts?.refresh()
        }
    }

    var phase: Phase {
        if let failure { return .failed(failure) }
        if let session { return .open(session) }
        return hasLaunched ? .signedOut : .launching
    }

    /// The mailbox on the screen.
    var session: MailSession? {
        _ = switchCount
        return sessions.first { $0.accountID == activeID }
    }

    // MARK: - Launch

    func start() async {
        guard !started else { return }
        started = true
        applyAppearance()
        do {
            let store = try environment.openStore()
            self.store = store
            let calendar = CalendarModel(store: store, settings: environment.settings)
            calendar.editor.accountOnScreen = { [weak self] in self?.activeID }
            calendar.editor.suggestPeople = { [weak self] account, text in
                self?.sessions.first { $0.accountID == account }?.directory.suggest(text) ?? []
            }
            calendar.onRefusedAnswer = { [weak self] text in
                // The calendar has a bar of its own for this.
                if let self, section == .mail { session?.showNotice(text) }
            }
            self.calendar = calendar
            let contacts = ContactsModel(store: store)
            self.contacts = contacts
            let reminders = EventReminderNotifier(store: store, center: environment.notifications, settings: environment.settings,
                                                  isEnabled: calendar.preferences.remindersEnabled)
            calendar.onPreferencesChange = { [weak calendar, weak reminders] in
                if let calendar { reminders?.isEnabled = calendar.preferences.remindersEnabled }
            }
            self.reminders = reminders
            // Restoring does not touch the network: credentials are in Keychain, messages in the database.
            var restored: [ConnectedAccount] = []
            for provider in environment.providers { restored += await provider.connector.restore() }

            let saved = try await store.accounts().fetch()
            var problems: [String] = []
            for account in saved {
                // A mailbox without credentials stays: its mail is here, and it only has to be signed in to again.
                let connected = restored.first { Self.isSame($0, account) }
                restored.removeAll { Self.isSame($0, account) }
                guard let backend = connected?.backend ?? signedOutBackend(kind: account.kind) else { continue }
                do {
                    sessions.append(try await makeSession(account, backend: backend, isSignedOut: connected == nil))
                    calendar.attach(account.id, backend: connected?.calendar)
                    contacts.attach(account.id, to: connected)
                    sessions.last?.screening.attach(connected?.filters)
                } catch {
                    problems.append("Couldn’t open \(account.email). \(ErrorText.describe(error))")
                }
            }
            // Credentials without a mailbox: the database has been lost.
            for connected in restored {
                do {
                    let account = try await register(connected)
                    sessions.append(try await makeSession(account, backend: connected.backend))
                    calendar.attach(account.id, backend: connected.calendar)
                    contacts.attach(account.id, to: connected)
                    sessions.last?.screening.attach(connected.filters)
                } catch {
                    problems.append("Couldn’t open \(connected.email). \(ErrorText.describe(error))")
                }
            }

            watchUnreadCounts(store)
            let last = environment.settings.string(forKey: Self.activeMailboxKey)
            if let session = sessions.first(where: { $0.key == last }) ?? sessions.first { show(session) }
            hasLaunched = true
            for session in sessions { session.start() }
            updateSystemEvents()
            if let problem = problems.first {
                if let session { session.showNotice(problem) } else { failure = problem }
            }
            if let response = pendingResponse {
                pendingResponse = nil
                respond(to: response)
            }
            let links = pendingLinks
            pendingLinks = []
            links.forEach(compose)
        } catch {
            failure = "\(Brand.name) couldn’t open its mail database. \(error.localizedDescription)"
        }
    }

    private static func isSame(_ connected: ConnectedAccount, _ account: Account) -> Bool {
        connected.kind == account.kind && connected.email.lowercased() == account.email.lowercased()
    }

    /// The mailbox's row in the database. The letter case of an address means nothing, but the database compares it
    /// exactly: a new address is written in lowercase, one that is already there keeps the case it was added with.
    private func register(_ connected: ConnectedAccount) async throws -> Account {
        guard let store else { throw StoreError.accountNotFound }
        if let known = try await store.accounts().fetch().first(where: { Self.isSame(connected, $0) }) { return known }
        let id = try await store.openAccount(kind: connected.kind, email: connected.email.lowercased())
        guard let account = try await store.accounts().fetch().first(where: { $0.id == id }) else { throw StoreError.accountNotFound }
        return account
    }

    private func signedOutBackend(kind: String) -> SignedOutBackend? {
        environment.providers.first { $0.kind == kind }.map { SignedOutBackend(capabilities: $0.capabilities) }
    }

    private func makeSession(_ account: Account, backend: any MailBackend, isSignedOut: Bool = false) async throws -> MailSession {
        guard let store else { throw StoreError.accountNotFound }
        var configuration = EngineConfiguration()
        // Sent is needed right away: Smart Inbox and the suggestions learn from it who the user writes to.
        configuration.eagerRoles = [.inbox, .sent]
        configuration.lateSendLimit = preferences.value.lateSendInterval
        if let demo = environment.demoUnsubscribe { configuration.sendOneClick = { try await demo.send($0) } }
        let engine = try await SyncEngine(store: store, account: account.id, backend: backend, configuration: configuration)
        let settings = MailboxSettings(defaults: environment.settings, kind: account.kind, email: account.email)
        if sessions.isEmpty { settings.adoptSharedValues() }
        let name = MailboxName(email: account.email, provider: environment.providers.first { $0.kind == account.kind }?.shortName ?? account.kind)
        let notifications = LabelledNotifications(environment.notifications) { [weak self] in
            (self?.sessions.count ?? 0) > 1 ? name.text : nil
        }
        let session = MailSession(account: account, name: name, store: store, engine: engine, settings: settings, preferences: preferences, isSignedOut: isSignedOut,
                           notifications: notifications,
                           hubspot: environment.makeHubspot?(account.email, StoreLoggedEmails(store: store, account: account.id)),
                           calendar: calendar.map { calendar in
                               CalendarLink(account: account.id, calendar: calendar, open: { [weak self] in self?.showInCalendar($0) },
                                            create: { [weak self] in self?.createEvent($0, for: account.id) })
                           })
        session.person.showElsewhere = { [weak self] in self?.showPerson($0) }
        return session
    }

    /// Opens the calendar on the day of this event, with its card.
    func showInCalendar(_ occurrence: EventOccurrence) {
        guard let calendar else { return }
        section = .calendar
        Task { await calendar.reveal(occurrence) }
    }

    /// Opens the editor in the calendar, filled in with this draft.
    private func createEvent(_ draft: EventDraft, for account: AccountID) {
        guard let calendar else { return }
        // Also when an event is being edited there already: the user sees what is in the way.
        section = .calendar
        calendar.editor.newEvent(draft, for: account)
    }

    /// The event of a reminder, which may have been shown a while ago.
    private func openEvent(_ id: EventOccurrence.ID) {
        guard let calendar else { return }
        section = .calendar
        // The card would come up under the open editor, and the editor may hold unsaved changes.
        guard calendar.editor.form == nil else { return }
        Task {
            if let occurrence = (try? await calendar.store.occurrence(id, zone: calendar.zone).fetch()) ?? nil {
                await calendar.reveal(occurrence)
            } else {
                calendar.editor.show(notice: "This event is no longer in the calendar.")
            }
        }
    }

    /// Mailboxes with the same address are told apart by their providers.
    private func updateNames() {
        let count = Dictionary(grouping: sessions) { $0.email.lowercased() }.mapValues(\.count)
        for session in sessions {
            let isAmbiguous = count[session.email.lowercased(), default: 0] > 1
            if session.name.isAmbiguous != isAmbiguous { session.name.isAmbiguous = isAmbiguous }
        }
    }

    // MARK: - Commands

    /// Everything that comes from servers.
    func refresh() {
        session?.refresh()
        calendar?.refresh()
        contacts?.refresh()
    }

    /// An event typed as a line of text, from either section.
    func quickAddEvent() {
        guard session != nil, let calendar else { return }
        showMainWindow()
        section = .calendar
        // The field would be under the open editor.
        if calendar.editor.form == nil { calendar.quickAdd.open() }
    }

    // MARK: - Switching

    /// Show this mailbox. The others go on synchronizing.
    func show(_ session: MailSession) {
        guard sessions.contains(where: { $0 === session }) else { return }
        for other in sessions where other !== session { other.isActive = false }
        activeID = session.accountID
        switchCount += 1
        session.isActive = true
        if NSApp.isActive { session.wasLookedAt() }
        environment.settings.set(session.key, forKey: Self.activeMailboxKey)
    }

    /// A click on a mailbox in the sidebar: its Inbox, whatever was open there.
    func showInbox(of session: MailSession) {
        session.openInbox()
        show(session)
    }

    /// A conversation chosen outside the main window.
    func open(_ conversation: PersonConversation) { open(conversation.id, in: conversation.accountID) }

    func open(_ message: MessageID, in account: AccountID) {
        guard let session = sessions.first(where: { $0.accountID == account }) else { return }
        section = .mail
        show(session)
        showMainWindow()
        session.openFromInbox(message)
    }

    /// The mailing lists of the mailbox on the screen.
    func showSubscriptions() { showWindow(SubscriptionsView.windowID) }

    /// Everything about a person, in the contacts window. They don't have to be a contact.
    func showPerson(_ address: EmailAddress) {
        contacts?.show(address)
        showWindow(ContactsView.windowID)
    }

    func addToContacts(_ person: PersonModel) {
        if let account = session?.accountID, let address = person.address { contacts?.add(address, to: account) }
    }

    /// Searches the mailbox on the screen for mail from and to a person.
    func searchMail(with emails: [String]) {
        if let session { search("with:" + emails.joined(separator: ","), in: session) }
    }

    /// Puts the text in the search field of the main window, over whatever was searched for.
    func search(_ text: String, in session: MailSession) {
        section = .mail
        show(session)
        showMainWindow()
        session.search.clear()
        session.search.query = text
    }

    /// VIPs are kept per mailbox, and a person is the same in all of them.
    func isVIP(_ emails: [String]) -> Bool {
        sessions.contains { session in emails.contains { session.isVIP(EmailAddress(email: $0)) } }
    }

    func setVIP(_ emails: [String], _ isVIP: Bool) {
        for session in sessions {
            for email in emails { session.setVIP(EmailAddress(email: email), isVIP) }
        }
    }

    // MARK: - Adding a mailbox

    func addAccount() {
        beginSignIn(nil)
        // There is nothing to choose from.
        if let only = signIn.providers.first, signIn.providers.count == 1 { signIn.choose(only) }
    }

    /// The server stopped accepting the mailbox's credentials, or they are gone.
    func signInAgain(to session: MailSession) {
        beginSignIn(session.email)
        if let provider = signIn.providers.first(where: { $0.kind == session.kind }) { signIn.choose(provider) }
    }

    private func beginSignIn(_ email: String?) {
        signIn.reset(expecting: email)
        // Without mailboxes the sign-in screen is there anyway.
        isAddingAccount = !sessions.isEmpty
    }

    func cancelAddingAccount() {
        isAddingAccount = false
        signIn.reset()
    }

    /// Signing in to an address that is already here refreshes it, or brings it back to life if it was waiting for a
    /// new sign-in.
    private func signedIn(to connected: ConnectedAccount) async throws {
        // An address that is being signed out of is erased first, and then added as a new one.
        await removal?.value
        let account = try await register(connected), expected = signIn.expectedEmail
        // A new password or new servers work only in a new session, so a mailbox with a password is always opened anew.
        let hasPassword = signIn.providers.contains { provider in
            if case .credentials = provider.signIn { provider.kind == connected.kind } else { false }
        }
        if let session = sessions.first(where: { $0.accountID == account.id }), !session.needsSignIn, !hasPassword {
            session.refresh()
            show(session)
        } else {
            let previous = sessions.first { $0.accountID == account.id }
            let drafts = previous?.composers.openIDs ?? []
            // One engine per account: the old one stops before the new one is created.
            await previous?.shutdown()
            let session = try await makeSession(account, backend: connected.backend)
            if let previous { await session.resume(from: previous, drafts: drafts) }
            if let index = sessions.firstIndex(where: { $0.accountID == account.id }) {
                sessions[index] = session
            } else {
                sessions.append(session)
            }
            show(session)
            session.start()
        }
        // Always anew: calendar or contacts access may be what this sign-in was for, and only the new backend has it.
        calendar?.attach(account.id, backend: connected.calendar)
        contacts?.attach(account.id, to: connected)
        sessions.first { $0.accountID == account.id }?.screening.attach(connected.filters)
        updateSystemEvents()
        isAddingAccount = false
        // The user is in the browser now.
        NSApp.activate()
        if let expected, expected.lowercased() != account.email.lowercased() {
            session?.showNotice("You signed in to \(account.email). \(expected) still needs you to sign in.")
        }
    }

    /// The user cancelled, but the provider had already let them in: don't leave credentials of a mailbox that is
    /// not here.
    private func discard(_ connected: ConnectedAccount) async {
        let isOpen = sessions.contains { $0.kind == connected.kind && $0.email.lowercased() == connected.email.lowercased() }
        if !isOpen { await connector(kind: connected.kind)?.signOut(email: connected.email) }
    }

    private func connector(kind: String) -> (any AccountConnector)? {
        environment.providers.first { $0.kind == kind }?.connector
    }

    // MARK: - Signing out

    /// Sign out of one mailbox: stop its synchronization, erase its messages from the disk, revoke its credentials.
    func signOut(of session: MailSession) async {
        guard leaving.insert(session.accountID).inserted else { return }
        defer { leaving.remove(session.accountID) }
        // Signing out erases the mailbox, and with it everything that is not on the server yet.
        await session.finishOutgoing(timeout: .seconds(10))
        let unsent = (try? await session.store.drafts(of: session.accountID).fetch().count) ?? 0
        let copies = (try? await session.store.pendingSentCopyCount(of: session.accountID).fetch()) ?? 0
        if let warning = SignOutWarning(mailbox: session.name.text, unsent: unsent, copies: copies), !Self.confirm(warning) { return }
        // Signing in again meanwhile has put a new session in its place.
        guard let index = sessions.firstIndex(where: { $0 === session }) else { return }
        sessions.remove(at: index)
        calendar?.detach(session.accountID)
        contacts?.detach(session.accountID)
        if activeID == session.accountID {
            activeID = nil
            if !sessions.isEmpty { show(sessions[min(index, sessions.count - 1)]) }
        }
        updateBadge()
        updateSystemEvents()
        if sessions.isEmpty { cancelAddingAccount() }

        let previous = removal, store = self.store, connector = connector(kind: session.kind)
        let task = Task {
            await previous?.value
            await session.shutdown()
            await session.removeNotifications()
            await reminders?.removeAll(of: session.accountID)
            try? await store?.removeAccount(session.accountID)
            // The mailbox's HubSpot connection goes with it. It is kept by address: another mailbox with the same one
            // (Google and IMAP) still needs it.
            let address = session.email.lowercased()
            if !sessions.contains(where: { $0.email.lowercased() == address }) { await session.hubspot?.disconnect() }
            // Senders whose images are allowed are mailbox data too.
            session.settings.removeAll()
            await connector?.signOut(email: session.email)
        }
        removal = task
        await task.value
    }

    private static func confirm(_ warning: SignOutWarning) -> Bool {
        let alert = NSAlert()
        alert.messageText = warning.title
        alert.informativeText = warning.text
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Sign Out Anyway").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - Quitting

    /// Something would be lost or delayed if the app quit right now.
    var hasUnfinishedMail: Bool { sessions.contains { $0.outgoingCount > 0 || !$0.composers.isEmpty } }

    /// Saves open messages and lets the outgoing ones of every mailbox go.
    func finishOutgoing(timeout: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            for session in sessions { group.addTask { await session.finishOutgoing(timeout: timeout) } }
        }
    }

    // MARK: - The process

    /// There is nothing to keep awake for without mailboxes, and nothing to remind of.
    private func updateSystemEvents() {
        if sessions.isEmpty {
            systemEvents.stop()
            reminders?.stop()
        } else {
            systemEvents.start()
            reminders?.start()
        }
    }

    private func watchUnreadCounts(_ store: Store) {
        countsTask = Task { [weak self] in
            do {
                for try await counts in store.inboxUnreadCounts().values {
                    guard let self, !Task.isCancelled else { return }
                    self.unreadCounts = counts
                    self.updateBadge()
                }
            } catch {}
        }
    }

    /// The same numbers as in the account menu, all together. The badge goes away together with the app.
    private func updateBadge() {
        let unread = preferences.value.dockBadge ? sessions.reduce(0) { $0 + unread(in: $1) } : 0
        NSApp.dockTile.badgeLabel = DockBadge.text(unread: unread)
    }

    private func preferencesChanged(from old: AppPreferences) {
        if preferences.value.appearance != old.appearance { applyAppearance() }
        if preferences.value.dockBadge != old.dockBadge { updateBadge() }
        for session in sessions { session.preferencesChanged(from: old) }
    }

    private func applyAppearance() { NSApp.appearance = preferences.appearance }

    func unread(in session: MailSession) -> Int { unreadCounts[session.accountID] ?? 0 }

    // MARK: - Links from other apps

    /// macOS brings `mailto:` links here. A new message opens in the mailbox on the screen.
    func open(_ urls: [URL]) {
        for link in urls.compactMap({ MailtoURL($0) }) {
            if hasLaunched { compose(link) } else { pendingLinks.append(link) }
        }
    }

    private func compose(_ link: MailtoURL) {
        NSApp.activate()
        // Without a mailbox there is nothing to write from: the sign-in screen says what to do.
        if let session { session.compose(link) } else { showMainWindow() }
    }

    // MARK: - Notifications

    func respond(to response: NotificationResponse) {
        // The browser comes forward, not the app; nothing here is needed for that, not even the mailbox.
        if response.action == .join {
            if let url = response.url { openURL(url) }
            return
        }
        guard hasLaunched else {
            pendingResponse = response
            return
        }
        // A notification of a mailbox that has been signed out since finds no session.
        guard let session = sessions.first(where: { $0.accountID == response.target.account }) else { return }
        // Archiving or marking as read happens where it is, without taking the user to that mailbox.
        if response.action?.opensApp ?? true {
            NSApp.activate()
            showMainWindow()
            // The calendar is the same for all mailboxes.
            if case .event = response.target {} else { show(session) }
        }
        switch (response.target, response.action) {
        case (.inbox, _): session.openInbox()
        case let (.returned(_, id), _): session.openFromInbox(id)
        case (.unsent, _): session.show(.scheduled)
        case let (.message(_, id), nil): session.openFromInbox(id)
        case let (.message(_, id), .archive): session.archive([id])
        case let (.message(_, id), .markRead): session.setRead([id], true)
        case let (.message(_, id), .reply): session.reply(.reply, to: id)
        case let (.event(_, id), nil): openEvent(id)
        case (.event, _), (.message, .join): break
        }
    }
}
