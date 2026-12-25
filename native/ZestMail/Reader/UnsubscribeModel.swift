import Foundation
import Observation
import ZestCore
import ZestEngine
import ZestStore

/// Leaving the mailing list an open message came from. Every open message of a conversation has its own.
///
/// Nothing leaves the Mac before a click. The ways, in the order of preference (`UnsubscribeOffer.method`): a request to
/// the sender's server, a message to the list, a page in the browser.
@Observable @MainActor
final class UnsubscribeModel {
    enum Step: Equatable {
        /// The offer, or that the user has left the list already.
        case start
        /// The user has to agree: to the message, or to the request if nobody vouches for the link.
        case asking
        case working
        /// The page is open in the browser. Only the user knows what came of it.
        case onPage
        case failed(String)
    }

    /// nil: the message does not come from a list, or its body is not loaded yet.
    private(set) var found: MessageUnsubscribe?
    private(set) var step = Step.start
    /// It has just been done here: the time to offer to clean up.
    private(set) var hasJustLeft = false

    private let store: Store
    private let engine: SyncEngine
    @ObservationIgnored private var id: MessageID?
    @ObservationIgnored private var observation: Task<Void, Never>?
    /// Opens the page of the list. Replaceable for checks.
    @ObservationIgnored var openPage: (URL) -> Void = { ExternalLinks.open($0) }

    init(store: Store, engine: SyncEngine) {
        self.store = store
        self.engine = engine
    }

    func show(_ id: MessageID?) {
        cancel()
        self.id = id
        step = .start
        hasJustLeft = false
        guard let id else { return found = nil }
        let query = store.unsubscribe(of: id)
        // Read at once: a bar that comes after the text would push it down.
        found = (try? query.fetchNow()) ?? nil
        observation = Task { [weak self] in
            // After an error the bar stays as it is: the reader reports the database itself.
            do {
                for try await new in query.values {
                    guard let self, !Task.isCancelled else { return }
                    if new != self.found { self.found = new }
                }
            } catch {}
        }
    }

    func cancel() {
        observation?.cancel(); observation = nil
    }

    // MARK: - What the bar says

    var method: UnsubscribeOffer.Method? { found?.offer.method }
    var isUnsubscribed: Bool { found?.unsubscribed != nil }

    /// Where the request goes or whom the message is for.
    var destination: String {
        switch method {
        case let .oneClick(url, _), let .page(url): url.host() ?? ""
        case .mail(let url): Self.address(url)
        case nil: ""
        }
    }

    /// The address of a `mailto:` link without the subject and the rest.
    static func address(_ url: URL) -> String {
        url.absoluteString.dropFirst("mailto:".count).split(separator: "?").first.flatMap { String($0).removingPercentEncoding } ?? ""
    }

    // MARK: - Actions

    func start() {
        switch method {
        case .oneClick(_, needsConfirmation: false): send()
        case .oneClick, .mail: step = .asking
        case .page: goToPage()
        case nil: break
        }
    }

    func dismiss() { step = .start }

    /// The user has agreed, or there was nothing to agree to.
    func send() {
        guard let id, step != .working else { return }
        step = .working
        // Goes on when another message is opened: the user has asked for it.
        Task { [engine] in
            do {
                let way = try await engine.unsubscribe(from: id)
                if way != nil { finish(id) } else if self.id == id { goToPage() }
            } catch {
                if self.id == id { step = .failed(ErrorText.describe(error)) }
            }
        }
    }

    /// The other way out when the request fails. nil: the list has no page.
    var page: URL? { found?.offer.web }

    func goToPage() {
        guard let page else { return }
        openPage(page)
        step = .onPage
    }

    /// The user says the page did it.
    func confirmPage() {
        guard let id else { return }
        Task { [engine] in
            do {
                try await engine.markUnsubscribed(from: id)
                finish(id)
            } catch {
                if self.id == id { step = .failed(ErrorText.describe(error)) }
            }
        }
    }

    /// Mail keeps coming: the user wants to try again.
    func offerAgain() {
        guard let id else { return }
        hasJustLeft = false
        Task { [engine] in try? await engine.markUnsubscribed(false, from: id) }
    }

    private func finish(_ id: MessageID) {
        guard self.id == id else { return }
        step = .start
        hasJustLeft = true
    }
}
