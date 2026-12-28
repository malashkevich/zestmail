import AppKit
import ZestCore
import ZestEngine
import ZestHubspot
import ZestMime
import ZestStore
import Foundation
import ImageIO
import Observation

/// Which messages are in HubSpot, kept in the app's database.
struct StoreLoggedEmails: LoggedEmails {
    let store: Store
    let account: AccountID
    func loggedEmail(_ messageKey: String) async throws -> String? { try await store.crmRecord(for: messageKey, account: account) }
    func rememberLoggedEmail(_ messageKey: String, _ emailID: String?) async throws {
        try await store.setCrmRecord(emailID, for: messageKey, account: account)
    }
}

/// The HubSpot panel beside the open message: the connection, the people in the message, what it's logged to.
///
/// HubSpot is asked only while the panel is on the screen. It is written to only by `createContact` and `save`.
@Observable @MainActor
final class HubspotModel {
    static let icon = "person.text.rectangle"

    enum Load<Value: Equatable>: Equatable {
        case loading
        case loaded(Value)
        case failed(String)

        var value: Value? { if case let .loaded(value) = self { value } else { nil } }
    }

    /// The open message as HubSpot needs it.
    struct OpenMessage: Equatable {
        var id: MessageID
        var detail: MessageDetail
        /// Without the texts: they are prepared only for logging.
        var message: LoggableMessage
    }

    /// nil until the saved connection has been read.
    private(set) var status: HubspotStatus?
    private(set) var isConnecting = false
    private(set) var connectError: String?

    /// Everyone in the open message but the user and those HubSpot is not shown for: the people you're dealing with first,
    /// colleagues after.
    private(set) var people: [EmailAddress] = []
    /// Somebody was left out of `people` because of their domain.
    private(set) var leavesOutPeople = false
    private(set) var selected: EmailAddress?
    private(set) var person: Load<CrmPerson> = .loading
    private(set) var creating: Set<String> = []
    /// Company logos by their address, kept while the app runs.
    private(set) var logos: [URL: NSImage] = [:]

    /// nil: there is nothing to log (a draft, no Message-ID, not loaded yet).
    private(set) var open: OpenMessage?
    private(set) var messageStatus: Load<CrmMessageStatus> = .loading
    private(set) var saving: Set<MessageID> = []

    /// Whether a message of the conversation is in HubSpot.
    enum LogState { case checking, logged, notLogged, unknown }
    private var logStates: [MessageID: LogState] = [:]

    /// How much wider the window has to be for the panel to fit. The reader measures it.
    var missingWidth: CGFloat = 0
    /// The person panel is in the same place.
    var isCovered = false
    /// The user has asked for this panel.
    @ObservationIgnored var onShow: () -> Void = {}

    private var isOpen: Bool {
        didSet { settings.set(isOpen, for: .hubspotPanelOpen) }
    }
    /// Without a connection the panel is there only while connecting, asked for in the account menu.
    private var showsConnect = false

    @ObservationIgnored var aliases: () -> Set<String> = { [] }
    @ObservationIgnored var onNotice: (String) -> Void = { _ in }

    private let service: HubspotService
    private let owner: String
    private let settings: MailboxSettings
    @ObservationIgnored private var shownID: MessageID?
    /// The addresses in the open message as they came, for when the hidden domains change.
    @ObservationIgnored private var addresses: [EmailAddress] = []
    /// The domains of everyone but the user in the open conversation.
    private var conversationDomains: Set<String> = []
    /// nil: the user has not touched the list.
    private var chosenHiddenDomains: [String]?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var personTask: Task<Void, Never>?
    @ObservationIgnored private var messageTask: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?

    init(service: HubspotService, owner: String, settings: MailboxSettings) {
        self.service = service
        self.owner = owner
        self.settings = settings
        isOpen = settings.bool(.hubspotPanelOpen) ?? true
        chosenHiddenDomains = settings.has(.hubspotHiddenDomains) ? settings.strings(.hubspotHiddenDomains) : nil
    }

    func start() { refreshStatus() }

    func cancel() {
        for task in [statusTask, connectTask, personTask, messageTask, checkTask] { task?.cancel() }
    }

    // MARK: - Panel

    private var isWanted: Bool { status?.isConnected == true ? isOpen && !isHiddenHere : showsConnect }
    var isPanelShown: Bool { isWanted && missingWidth == 0 && !isCovered }

    /// HubSpot usually belongs to one mailbox, the work one. In the others nothing in the window mentions it.
    var isOffered: Bool { status?.isConnected == true && !isHiddenHere || isPanelShown }
    /// The account menu offers to connect.
    var canConnect: Bool { status?.isConnected == false && !isConnecting }

    func toggle() {
        guard let status else { return }
        let show = !isPanelShown
        if status.isConnected {
            if !show || makeRoom() {
                isOpen = show
                if show { onShow() }
            }
        } else if !show {
            cancelConnecting()
            showsConnect = false
        }
    }

    /// "Connect HubSpot…" in the account menu: the panel shows how it goes.
    func connectFromMenu() {
        guard canConnect else { return }
        showsConnect = makeRoom()
        if showsConnect { onShow() }
        connect()
    }

    private func makeRoom() -> Bool {
        if missingWidth == 0 || Self.widenWindow(by: missingWidth) { return true }
        onNotice("There’s no room for HubSpot. Make the window wider or the other columns narrower.")
        return false
    }

    static func widenWindow(by width: CGFloat) -> Bool {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.isMailWindow }),
              let screen = window.screen?.visibleFrame, window.frame.width + width <= screen.width else { return false }
        var frame = window.frame
        frame.size.width += width
        frame.origin.x = max(screen.minX, min(frame.origin.x, screen.maxX - frame.width))
        window.setFrame(frame, display: true)
        return true
    }

    // MARK: - Hidden domains

    /// HubSpot is not shown for people on these. Until the user changes the list, it is the company the mailbox belongs to:
    /// colleagues are not in the CRM.
    var hiddenDomains: [String] { chosenHiddenDomains ?? ownDomains.names }

    func setHiddenDomains(_ domains: [String]) {
        chosenHiddenDomains = domains
        settings.set(domains, for: .hubspotHiddenDomains)
        setPeople(addresses, keepSelection: true)
        if isHiddenHere { show(nil, nil) }
    }

    /// Everybody in the open conversation is on a hidden domain. One with the user alone is not such.
    var isHiddenHere: Bool {
        guard !conversationDomains.isEmpty else { return false }
        let hidden = OwnDomains(domains: hiddenDomains)
        return conversationDomains.allSatisfy(hidden.contains)
    }

    /// The reader has opened a conversation between these people. It says so with the panel hidden too: this is what decides
    /// whether there is a panel.
    func conversationChanged(_ people: [EmailAddress]) {
        conversationDomains = Set(people.filter { !isOwn($0) }.compactMap { OwnDomains.domain(of: $0.email) })
        // The panel may have started asking before it was known.
        if isHiddenHere { show(nil, nil) }
    }

    // MARK: - Connection

    private func refreshStatus() {
        statusTask = Task {
            let status = await service.status()
            if !Task.isCancelled { self.status = status }
        }
    }

    func connect() {
        guard !isConnecting else { return }
        isConnecting = true
        connectError = nil
        connectTask = Task {
            do {
                let status = try await service.connect()
                self.status = status
                isOpen = true
                showsConnect = false
                NSApp.activate()
                reload()
            } catch where error is CancellationError || Task.isCancelled {
                showsConnect = false
            } catch {
                connectError = ErrorText.describe(error)
                if !isPanelShown { onNotice("Couldn’t connect HubSpot. \(ErrorText.describe(error))") }
            }
            isConnecting = false
        }
    }

    func cancelConnecting() { connectTask?.cancel() }

    func disconnect() async {
        connectTask?.cancel()
        personTask?.cancel()
        messageTask?.cancel()
        checkTask?.cancel()
        logStates = [:]
        do {
            try await service.disconnect()
        } catch {
            onNotice("Couldn’t disconnect HubSpot. \(ErrorText.describe(error))")
        }
        status = await service.status()
        showsConnect = false
    }

    // MARK: - The open message

    /// The panel shows this message. Called again when its body has loaded.
    func show(_ header: ReaderModel.Header?, _ detail: MessageDetail?) {
        guard let header else {
            shownID = nil; addresses = []; people = []; leavesOutPeople = false; selected = nil; open = nil
            personTask?.cancel(); messageTask?.cancel()
            return
        }
        if shownID != header.id {
            shownID = header.id
            open = nil
            messageStatus = .loading
            messageTask?.cancel()
            // Reply-To is known only from the message itself: it joins once the body is there.
            setPeople(header.row.from + header.row.to + header.cc, keepSelection: false)
        }
        guard let detail, detail.id == header.id, open?.id != header.id else { return }
        let id = header.id
        messageTask?.cancel()
        messageTask = Task {
            let original = await Self.read(detail)
            guard !Task.isCancelled, shownID == id else { return }
            setPeople(detail.row.from + (original?.replyTo ?? []) + detail.row.to + detail.cc, keepSelection: true)
            guard !detail.row.isDraft, let from = detail.row.from.first, let messageID = original?.messageID ?? detail.rfcMessageID,
                  !messageID.isEmpty else { return }
            open = OpenMessage(id: id, detail: detail, message: LoggableMessage(
                messageID: messageID, subject: detail.row.subject, date: original?.date ?? detail.row.date, sent: isOwn(from),
                from: from, to: detail.row.to, cc: detail.cc))
            await loadMessageStatus()
        }
    }

    private func isOwn(_ address: EmailAddress) -> Bool {
        let key = Self.key(address)
        return key == owner.lowercased() || aliases().contains(key)
    }

    private static func key(_ address: EmailAddress) -> String { address.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    var ownDomains: OwnDomains { OwnDomains(emails: aliases().union([owner])) }

    private func setPeople(_ addresses: [EmailAddress], keepSelection: Bool) {
        self.addresses = addresses
        var seen: Set<String> = []
        let everyone = addresses.filter { !$0.email.isEmpty && !isOwn($0) && seen.insert(Self.key($0)).inserted }
        let hidden = OwnDomains(domains: hiddenDomains)
        let others = everyone.filter { !hidden.contains(OwnDomains.domain(of: $0.email)) }
        leavesOutPeople = others.count < everyone.count
        people = Array(ownDomains.othersFirst(others) { OwnDomains.domain(of: $0.email) }.prefix(8))
        if keepSelection, let selected, people.contains(where: { Self.key($0) == Self.key(selected) }) { return }
        select(people.first)
    }

    func select(_ address: EmailAddress?) {
        selected = address
        loadPerson()
    }

    private func loadPerson(fresh: Bool = false) {
        personTask?.cancel()
        guard let selected, status?.isReady == true else { return }
        person = .loading
        personTask = Task {
            do {
                let found = try await service.person(selected.email, fresh: fresh)
                if !Task.isCancelled { person = .loaded(found) }
            } catch {
                if !Task.isCancelled { person = .failed(describe(error)) }
            }
        }
    }

    private func loadMessageStatus() async {
        guard let open, status?.isReady == true else { return }
        messageStatus = .loading
        do {
            let found = try await service.messageStatus(open.message)
            if !Task.isCancelled, self.open?.id == open.id { messageStatus = .loaded(found) }
            logStates[open.id] = found.logged == nil ? .notLogged : .logged
        } catch {
            if !Task.isCancelled, self.open?.id == open.id { messageStatus = .failed(describe(error)) }
        }
    }

    // MARK: - The conversation

    /// nil: nothing is known yet, or there is nothing to log (a draft).
    func logState(of id: MessageID) -> LogState? {
        guard open?.id == id else { return logStates[id] }
        return switch messageStatus {
        case .loading: logStates[id] ?? .checking
        case let .loaded(status): status.logged == nil ? .notLogged : .logged
        case .failed: .unknown
        }
    }

    /// Finds out which messages of the conversation are in HubSpot, newest first and one at a time: HubSpot allows
    /// only a few searches per second. The message in the panel is not among them: `show` asks about it.
    /// - Parameter messages: empty when the panel is hidden: then nothing is asked.
    func check(_ messages: [ConversationMessage]) {
        checkTask?.cancel()
        for (id, state) in logStates where state == .checking { logStates[id] = nil }
        guard status?.isReady == true else { return }
        let unknown = messages.reversed().filter { !$0.row.isDraft && $0.rfcMessageID?.isEmpty == false
            && logStates[$0.id] != .logged && logStates[$0.id] != .notLogged }
        guard !unknown.isEmpty else { return }
        checkTask = Task {
            for item in unknown {
                guard let from = item.row.from.first, let messageID = item.rfcMessageID else { continue }
                logStates[item.id] = .checking
                do {
                    let isLogged = try await service.isLogged(LoggableMessage(
                        messageID: messageID, subject: item.row.subject, date: item.row.date, sent: isOwn(from), from: from,
                        to: item.row.to, cc: item.cc))
                    guard !Task.isCancelled else { return }
                    logStates[item.id] = isLogged ? .logged : .notLogged
                } catch {
                    guard !Task.isCancelled else { return }
                    // The panel says what is wrong; the rest would fail the same way.
                    for item in unknown where logStates[item.id] == .checking || logStates[item.id] == nil { logStates[item.id] = .unknown }
                    return
                }
            }
        }
    }

    func loadLogo(_ company: CrmCompany) async {
        guard let url = company.logoURL, logos[url] == nil, let data = await service.logo(company),
              let image = await Self.thumbnail(data) else { return }
        logos[url] = NSImage(cgImage: image, size: .zero)
    }

    /// Logos come in any size; the panel shows them small.
    @concurrent private nonisolated static func thumbnail(_ data: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 128,
        ] as CFDictionary)
    }

    func retryPerson() { loadPerson(fresh: true) }

    func retryMessage() {
        messageTask?.cancel()
        messageTask = Task { await loadMessageStatus() }
    }

    /// The network is back.
    func retryIfFailed() {
        if case .failed = person { retryPerson() }
        if case .failed = messageStatus { retryMessage() }
    }

    private func reload() {
        loadPerson(fresh: true)
        if open != nil { retryMessage() }
    }

    private func describe(_ error: any Error) -> String {
        if let error = error as? HubspotError, [.needsReconnect, .notConnected].contains(error) { refreshStatus() }
        return ErrorText.describe(error)
    }

    // MARK: - Changes in HubSpot

    func createContact(_ address: EmailAddress) {
        let key = Self.key(address)
        guard creating.insert(key).inserted else { return }
        Task {
            do {
                let created = try await service.createContact(address.email, name: address.name)
                if let selected, Self.key(selected) == key { person = .loaded(created) }
                // The new contact is something to log the message to.
                if messageStatus.value?.logged == nil, open != nil { retryMessage() }
            } catch {
                onNotice("Couldn’t add \(address.displayName) to HubSpot. \(describe(error))")
            }
            creating.remove(key)
        }
    }

    /// Logs the open message, or changes what it's associated with if it's already logged.
    func save(_ records: [CrmRecord]) {
        guard let open, let current = messageStatus.value, current.logged != nil || !records.isEmpty,
              saving.insert(open.id).inserted else { return }
        Task {
            do {
                var message = open.message
                (message.html, message.text) = await Self.texts(open.detail)
                let logged = try await service.log(message, to: records.map(\.id))
                logStates[open.id] = .logged
                if self.open?.id == open.id { messageStatus = .loaded(CrmMessageStatus(logged: logged)) }
            } catch {
                onNotice("Couldn’t log “\(open.message.subject)” to HubSpot. \(describe(error))")
            }
            saving.remove(open.id)
        }
    }

    func search(_ query: String) async throws -> [CrmRecord] { try await service.searchRecords(query) }

    // MARK: - Reading the message

    private struct Original: Sendable { var messageID: String?, date: Date?, replyTo: [EmailAddress] }

    /// What the database doesn't have. The date is from the message's own header: the server's may differ, and
    /// HubSpot is searched by the time of sending.
    @concurrent private nonisolated static func read(_ detail: MessageDetail) async -> Original? {
        guard let url = detail.body?.rawURL, let raw = try? Data(contentsOf: url), let parsed = try? MimeParser.parse(raw) else { return nil }
        return Original(messageID: parsed.messageID, date: parsed.date, replyTo: parsed.replyTo.map { EmailAddress(name: $0.name, email: $0.email) })
    }

    /// The message's content for HubSpot: sanitized HTML and text.
    @concurrent private nonisolated static func texts(_ detail: MessageDetail) async -> (String?, String?) {
        guard let message = ParsedMessage(detail) else { return (nil, nil) }
        let text = message.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (message.html == nil ? nil : MessageRenderer.quotableHTML(message),
                text.isEmpty ? message.html.map(PlainText.from(html:)) : text)
    }
}
