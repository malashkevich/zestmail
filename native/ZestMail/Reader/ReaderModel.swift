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

        /// For the views that do not show whether the message is read: opening it changes that a moment later.
        var withoutReadMark: Header {
            var header = self
            header.row.isRead = true
            return header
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

        fileprivate var header: Header? {
            switch self {
            case .empty: nil
            case let .loading(header), let .loaded(header, _): header
            case let .failed(header, _): header
            }
        }

        fileprivate var content: Content? { if case let .loaded(_, content) = self { content } else { nil } }

        fileprivate var problem: Problem? { if case let .failed(_, problem) = self { problem } else { nil } }
    }

    private(set) var state: State = .empty {
        didSet {
            let header = state.header, content = state.content, problem = state.problem
            if header != self.header { self.header = header }
            if content != self.content { self.content = content }
            if problem != self.problem { self.problem = problem }
        }
    }

    // The parts of the state, each changing only by itself: a view that shows the header is not drawn again when the text is ready.
    private(set) var header: Header?
    /// nil until it is ready for display.
    private(set) var content: Content?
    private(set) var problem: Problem?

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
    /// The mailing list the message came from.
    let unsubscribe: UnsubscribeModel

    private let store: Store
    private let engine: SyncEngine
    private let images: RemoteImages
    /// Messages whose images are shown until the end of the session.
    @ObservationIgnored private var allowedOnce: Set<MessageID> = []

    @ObservationIgnored private var openID: MessageID?
    /// The message whose body is shown or being prepared for display.
    @ObservationIgnored private var source: MessageDetail?
    // After cancellation none of these tasks changes the state: each one checks for cancellation after waiting.
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var bodyTask: Task<Void, Never>?
    @ObservationIgnored private var renderTask: Task<Void, Never>?

    /// How long to wait before asking the server for the body.
    private let loadDelay: Duration

    init(store: Store, engine: SyncEngine, images: RemoteImages, calendar: CalendarLink? = nil, loadDelay: Duration = .zero) {
        self.loadDelay = loadDelay
        self.store = store
        self.engine = engine
        self.images = images
        invitation = InvitationModel(store: store, link: calendar)
        unsubscribe = UnsubscribeModel(store: store, engine: engine)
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
        unsubscribe.show(id)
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
        unsubscribe.cancel()
    }

    // MARK: - Remote images

    /// "Show Images": show remote images in this message (until the end of the session).
    func allowRemoteImages() {
        guard let source else { return }
        allowedOnce.insert(source.id)
        render()
    }

    /// The sender's address for which the choice can be remembered.
    var remoteImagesSender: String? { currentRow.flatMap(Self.sender) }

    /// The settings show everyone's images, so there is nothing to remember about one sender.
    var showsAllRemoteImages: Bool { images.showsAll }

    /// Always show images in messages from this sender. Remembered between launches. Turning it off hides the
    /// images in the open message too.
    var alwaysShowsImagesFromSender: Bool {
        get { remoteImagesSender.map(images.trusts) ?? false }
        set {
            guard let header, let sender = remoteImagesSender else { return }
            if !newValue { allowedOnce.remove(header.id) }
            images.setTrusted(sender, newValue)
            render()
        }
    }

    /// The settings or the trusted senders have changed.
    func remoteImagesChanged() { render() }

    private static func sender(of row: MessageRow) -> String? {
        guard let email = row.from.first?.email.trimmingCharacters(in: .whitespaces).lowercased(), !email.isEmpty else { return nil }
        return email
    }

    private func allowsRemoteImages(_ message: MessageDetail) -> Bool {
        if allowedOnce.contains(message.id) || Self.sender(of: message.row).map(images.trusts) == true { return true }
        return images.showsAll && !isInJunk(message)
    }

    private func isInJunk(_ message: MessageDetail) -> Bool {
        let mailboxes = header?.id == message.id ? header?.mailboxIDs ?? [] : message.mailboxIDs
        return mailboxes.contains { ((try? store.mailbox($0).fetchNow()) ?? nil)?.role == .junk }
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
        let options = RenderOptions(allowRemoteImages: allowsRemoteImages(source), darkMode: darkMode)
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
