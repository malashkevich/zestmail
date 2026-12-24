import ZestCore
import ZestEngine
import ZestMime
import ZestStore
import Foundation
import Observation

/// The open message: observing it in the database, loading the body through the engine, preparing HTML for
/// display.
///
/// The header (flags, containers) and the content update independently: a flag change alters only `Header`
/// while `Content` stays the same, so the web view reloads nothing.
@Observable @MainActor
final class ReaderModel {
    /// Everything the header and the action bar show. Changes together with the message in the database.
    struct Header: Identifiable, Equatable {
        var row: MessageRow
        var cc: [EmailAddress]
        var mailboxIDs: Set<MailboxID>
        var id: MessageID { row.id }

        init(_ detail: MessageDetail) {
            row = detail.row
            cc = detail.cc
            mailboxIDs = detail.mailboxIDs
        }
    }

    /// Content ready for display.
    struct Content: Equatable {
        /// Without images embedded in the HTML.
        var attachments: [StoredAttachment]
        var rendered: RenderedMessage
        /// The previous messages quoted at the end. The thread shows them anyway, so they start hidden.
        var quote: RenderedMessage?
        var remoteImagesAllowed: Bool
        /// The message with its body. Its flags may be out of date: `Header` has the current ones.
        var message: MessageDetail
    }

    /// Why the message is not shown.
    enum Problem: Equatable {
        /// The body is not in the database and there is no network.
        case offline
        /// The message was received but could not be parsed.
        case damaged
        /// The database itself cannot be read; the observation is interrupted.
        case database(String)
        case other(String)

        init(_ error: any Error) {
            switch error {
            case BackendError.offline: self = .offline
            case EngineError.unreadableMessage: self = .damaged
            default: self = .other(ErrorText.describe(error))
            }
        }
    }

    enum State: Equatable {
        case empty
        case loading(Header)
        case loaded(Header, Content)
        /// There is no header if even that could not be read.
        case failed(Header?, Problem)
    }

    private(set) var state: State = .empty

    /// The dark theme affects how HTML is prepared. The view changes it.
    var darkMode = false {
        didSet { if darkMode != oldValue { render() } }
    }

    var showsQuote = false

    /// There are earlier messages in the thread: even a forward repeats what is above it.
    @ObservationIgnored var followsEarlier = false {
        didSet { if followsEarlier != oldValue { render() } }
    }

    /// The open message disappeared from the database.
    @ObservationIgnored var onMessageGone: (@MainActor (MessageID) -> Void)?

    /// The invitation the message carries.
    let invitation: InvitationModel

    private let store: Store
    private let engine: SyncEngine
    private var remoteImages: RemoteImagePermissions

    @ObservationIgnored private var openID: MessageID?
    /// The message whose body is shown or being prepared for display.
    @ObservationIgnored private var source: MessageDetail?
    // After cancellation none of these tasks changes the state: each one checks for cancellation after waiting.
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var bodyTask: Task<Void, Never>?
    @ObservationIgnored private var renderTask: Task<Void, Never>?

    /// How long to wait before asking the server for the body.
    private let loadDelay: Duration

    init(store: Store, engine: SyncEngine, settings: MailboxSettings, calendar: CalendarLink? = nil, loadDelay: Duration = .zero) {
        self.loadDelay = loadDelay
        self.store = store
        self.engine = engine
        remoteImages = RemoteImagePermissions(settings: settings)
        invitation = InvitationModel(store: store, link: calendar)
    }

    var header: Header? {
        switch state {
        case .empty: nil
        case let .loading(header), let .loaded(header, _): header
        case let .failed(header, _): header
        }
    }

    var content: Content? {
        if case let .loaded(_, content) = state { content } else { nil }
    }

    /// The row of the open message with the current flags.
    var currentRow: MessageRow? { header?.row }

    func show(_ id: MessageID?) {
        cancel()
        openID = id
        source = nil
        showsQuote = false
        followsEarlier = false
        invitation.show(id)
        guard let id else {
            state = .empty
            return
        }
        let query = store.message(id)
        // The first read is immediate: the header changes in the same frame as the selection in the list. If
        // the message is already gone or the database cannot be read, the observation will report it.
        if let detail = try? query.fetchNow() {
            receive(detail)
        } else {
            state = .empty
        }
        let values = query.values
        observation = Task { [weak self] in
            do {
                for try await detail in values {
                    guard let self, !Task.isCancelled else { return }
                    guard let detail else {
                        self.messageGone(id)
                        return
                    }
                    self.receive(detail)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.fail(.database(ErrorText.describe(error)))
            }
        }
    }

    /// "Try Again".
    func retry() {
        guard case let .failed(header, problem) = state, let openID else { return }
        guard let header else { return show(openID) }
        if case .database = problem { return show(openID) }
        state = .loading(header)
        loadBody(openID)
    }

    /// Stop all work. What is shown stays on the screen.
    func cancel() {
        observation?.cancel(); observation = nil
        bodyTask?.cancel(); bodyTask = nil
        renderTask?.cancel(); renderTask = nil
        invitation.cancel()
    }

    // MARK: - Remote images

    /// "Show Images": show remote images in this message (until the end of the session).
    func allowRemoteImages() {
        guard let source else { return }
        remoteImages.allow(source.id)
        render()
    }

    /// The sender's address for which the choice can be remembered.
    var remoteImagesSender: String? { currentRow.flatMap(RemoteImagePermissions.sender) }

    /// Always show images in messages from this sender. Remembered between launches. Turning it off hides the
    /// images in the open message too.
    var alwaysShowsImagesFromSender: Bool {
        get { remoteImagesSender.map(remoteImages.isRemembered) ?? false }
        set {
            guard let header, let sender = remoteImagesSender else { return }
            remoteImages.remember(sender, newValue)
            if !newValue { remoteImages.disallow(header.id) }
            render()
        }
    }

    // MARK: - Message from the database

    private func receive(_ detail: MessageDetail) {
        setHeader(Header(detail))
        switch detail.bodyState {
        case .loaded:
            guard let body = detail.body else { return fail(.damaged) }
            guard source?.body != body else { return }
            source = detail
            // The body may have come after an error too: someone else loaded it.
            if case let .failed(header?, _) = state { state = .loading(header) }
            render()
        case .none:
            // We don't retry by ourselves after an error: "Try Again" does that.
            guard source == nil, bodyTask == nil, case .loading = state else { return }
            loadBody(detail.id)
        case .failed:
            // A repeated load is running: wait for its outcome.
            if bodyTask == nil { fail(.damaged) }
        }
    }

    /// Update the header without touching the content. For another message, start from the loading state.
    private func setHeader(_ new: Header) {
        guard new != header else { return }
        guard new.id == header?.id else {
            state = .loading(new)
            return
        }
        switch state {
        case .empty, .loading: state = .loading(new)
        case let .loaded(_, content): state = .loaded(new, content)
        case let .failed(_, problem): state = .failed(new, problem)
        }
    }

    private func messageGone(_ id: MessageID) {
        cancel()
        openID = nil
        source = nil
        state = .empty
        onMessageGone?(id)
    }

    /// An error does not hide a message that is already shown.
    private func fail(_ problem: Problem) {
        guard source == nil else { return }
        state = .failed(header, problem)
    }

    // MARK: - Loading the body

    /// Asks the engine to load the body; the body itself comes through observation.
    private func loadBody(_ id: MessageID) {
        bodyTask?.cancel()
        let engine = self.engine, delay = loadDelay
        bodyTask = Task { [weak self] in
            var failure: (any Error)?
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                try await engine.loadBody(id)
            } catch {
                failure = error
            }
            guard let self, !Task.isCancelled else { return }
            self.bodyTask = nil
            if let failure, !(failure is CancellationError) { self.fail(Problem(failure)) }
        }
    }

    // MARK: - Preparing for display

    /// Prepares the HTML again: the body, the theme or the permission for images has changed. The previous
    /// content stays until it is ready.
    private func render() {
        guard let source else { return }
        renderTask?.cancel()
        let options = RenderOptions(allowRemoteImages: remoteImages.isAllowed(source.row), darkMode: darkMode)
        let followsEarlier = followsEarlier
        renderTask = Task { [weak self] in
            let rendered = await Self.render(source, options: options, followsEarlier: followsEarlier)
            guard let self, !Task.isCancelled, let rendered, let header = self.header, header.id == source.id else { return }
            self.state = .loaded(header, Content(
                attachments: source.body?.attachments.filter { !$0.isInline } ?? [],
                rendered: rendered.message, quote: rendered.quote, remoteImagesAllowed: options.allowRemoteImages, message: source))
        }
    }

    /// Off the main thread: reads embedded images from disk and sanitizes HTML.
    @concurrent
    private nonisolated static func render(_ detail: MessageDetail, options: RenderOptions,
                                           followsEarlier: Bool) async -> (message: RenderedMessage, quote: RenderedMessage?)? {
        guard !Task.isCancelled, let message = ParsedMessage(detail) else { return nil }
        return MessageRenderer.renderParts(message, options: options, followsEarlier: followsEarlier)
    }
}

/// Who is allowed remote images: individual messages until the end of the session, senders permanently.
struct RemoteImagePermissions {
    private let settings: MailboxSettings
    private var messages: Set<MessageID> = []

    init(settings: MailboxSettings) {
        self.settings = settings
    }

    static func sender(of row: MessageRow) -> String? {
        guard let email = row.from.first?.email.trimmingCharacters(in: .whitespaces).lowercased(), !email.isEmpty else { return nil }
        return email
    }

    func isAllowed(_ row: MessageRow) -> Bool {
        messages.contains(row.id) || Self.sender(of: row).map(isRemembered) ?? false
    }

    /// Always from the settings: every open message of a conversation has its own copy of this value.
    private var senders: Set<String> { Set(settings.strings(.remoteImageSenders)) }

    func isRemembered(_ sender: String) -> Bool { senders.contains(sender) }

    mutating func allow(_ id: MessageID) { messages.insert(id) }
    mutating func disallow(_ id: MessageID) { messages.remove(id) }

    mutating func remember(_ sender: String, _ isRemembered: Bool) {
        var senders = senders
        if isRemembered { senders.insert(sender) } else { senders.remove(sender) }
        settings.set(senders.sorted(), for: .remoteImageSenders)
    }
}
