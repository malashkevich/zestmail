import ZestCore
import ZestEngine
import ZestStore
import Foundation
import Observation

/// The thread around the open message: its other messages as cards, each with its own body. They are open from the
/// start, except drafts and what is far from the open message.
///
/// The open message itself stays with `MailSession.reader`: the toolbar, the keys and the reply dock are about it.
@Observable @MainActor
final class ConversationModel {
    /// Oldest first, with the open one among them. Empty until known.
    private(set) var messages: [ConversationMessage] = []
    private(set) var openID: MessageID?
    private(set) var expanded: Set<MessageID> = []
    /// The message the HubSpot panel is about, if not the open one.
    private(set) var focusedID: MessageID?
    /// The open message stays in sight while the messages around it are still getting their height. Until the user
    /// scrolls or changes something in the thread.
    private(set) var isPinned = true
    /// The messages on the screen have been drawn, or it has taken too long. Before that only the open message is shown: the
    /// cards around it would grow one after another as they get their height, so they come all at once.
    private(set) var isSettled = true
    /// The cards around the open message are in the column, seen or not. They come a frame after it: each of them is a page of its
    /// own to build, and the click must not wait for what is not visible yet.
    private(set) var hasCards = true
    @ObservationIgnored private var joining: Task<Void, Never>?
    /// Finishes the layout of the column before the screen is updated. Set by the view. Not to be called while a view is updated.
    @ObservationIgnored var layoutNow: (() -> Void)?
    /// The user has scrolled already, but the cards above are not in their place yet.
    @ObservationIgnored private var unpinsWhenSettled = false
    @ObservationIgnored private var drawn: Set<MessageID> = []
    #if DEBUG
    /// For the performance check: the pages that are on the screen with their real height.
    var drawnForDebug: Set<MessageID> { drawn }
    #endif
    @ObservationIgnored private var settling: Task<Void, Never>?
    private static let settleLimit: Duration = .milliseconds(500)
    /// Going through the list with the arrow keys must not send requests for every message: a message opened this soon after
    /// another one asks the server only if it stays open for as long. One opened by itself asks at once.
    private static let walkPace: Duration = .milliseconds(300)
    @ObservationIgnored private var lastShown: ContinuousClock.Instant?
    /// Few at first: every open message is a page of its own to load and draw.
    private static let firstEarlier = 3, moreEarlier = 10, openLater = 5
    private var shownEarlier = ConversationModel.firstEarlier
    /// Tells the open message whether anything comes before it in the thread.
    @ObservationIgnored var onOpenFollowsEarlier: (@MainActor (Bool) -> Void)?

    /// The dark theme affects how HTML is prepared. The view changes it.
    var darkMode = false {
        didSet { for reader in readers.values { reader.darkMode = darkMode } }
    }

    private let store: Store
    private let engine: SyncEngine
    private let images: RemoteImages
    private let calendar: CalendarLink?
    private var readers: [MessageID: ReaderModel] = [:]
    @ObservationIgnored private var threadID: ThreadID?
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Threads the server has been asked about: new messages come with synchronization.
    @ObservationIgnored private var complete: Set<ThreadID> = []

    init(store: Store, engine: SyncEngine, images: RemoteImages, calendar: CalendarLink? = nil) {
        self.calendar = calendar
        self.store = store
        self.engine = engine
        self.images = images
    }

    /// There is something to show besides the open message.
    var isConversation: Bool { messages.count > 1 && messages.contains { $0.id == openID } }
    var earlier: ArraySlice<ConversationMessage> { isConversation ? messages.prefix { $0.id != openID } : [] }
    var later: ArraySlice<ConversationMessage> { isConversation ? messages.drop { $0.id != openID }.dropFirst() : [] }

    /// A single hidden message is shown right away: its line would take almost as much place.
    var visibleEarlier: ArraySlice<ConversationMessage> { earlier.suffix(earlier.count <= shownEarlier + 1 ? earlier.count : shownEarlier) }
    var hiddenCount: Int { earlier.count - visibleEarlier.count }

    /// See `ReaderModel.remoteImagesChanged()`.
    func remoteImagesChanged() { for reader in readers.values { reader.remoteImagesChanged() } }

    func reader(for id: MessageID) -> ReaderModel? { readers[id] }

    func show(_ row: MessageRow?) {
        cancel()
        openID = row?.id
        threadID = row?.threadID
        messages = []; readers = [:]; expanded = []; focusedID = nil
        isPinned = true; unpinsWhenSettled = false; shownEarlier = Self.firstEarlier
        drawn = []; settling?.cancel(); isSettled = true; joining?.cancel(); hasCards = true
        guard let row else { return }
        let now = ContinuousClock.now
        let pause: Duration = lastShown.map { now - $0 < Self.walkPace } == true ? Self.walkPace : .zero
        lastShown = now
        guard let thread = row.threadID else { return }
        let query = store.conversation(thread, including: row.id)
        // The first read is immediate: whether the message is alone decides how the column looks.
        receive((try? query.fetchNow()) ?? [], loadDelay: pause)
        if isConversation {
            isSettled = false
            settle(after: Self.settleLimit)
            hasCards = false
            joining = Task { [weak self] in
                // Longer than the pause between two steps of a walk: the cards of what is passed by are not built at all.
                try? await Task.sleep(for: pause > .zero ? .milliseconds(100) : .milliseconds(16))
                if !Task.isCancelled { self?.hasCards = true }
            }
        }
        observation = Task { [weak self] in
            // After an error the cards stay as they are: the open message reports the database itself.
            guard let values = self.map({ _ in query.values }) else { return }
            do {
                for try await messages in values {
                    guard let self, !Task.isCancelled else { return }
                    self.receive(messages)
                }
            } catch {}
        }
        loadThread(after: pause)
    }

    /// Asks the server for the rest of the thread. Called again when the network is back.
    func retry() { loadThread() }

    private func loadThread(after delay: Duration = .zero) {
        guard let threadID, !complete.contains(threadID) else { return }
        loading?.cancel()
        let engine = self.engine
        loading = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            do {
                try await engine.loadThread(threadID)
                self?.complete.insert(threadID)
            } catch {
                // Not worth a notice: what is known is on the screen, and opening the thread asks again.
            }
        }
    }

    private func receive(_ new: [ConversationMessage], loadDelay: Duration = .zero) {
        guard new != messages else { return }
        let before = Set(messages.map(\.id)), known = Set(new.map(\.id))
        messages = new
        for id in readers.keys where !known.contains(id) { close(id) }
        for (id, reader) in readers { reader.followsEarlier = id != messages.first?.id }
        onOpenFollowsEarlier?(!earlier.isEmpty)
        open((visibleEarlier + later.prefix(Self.openLater)).filter { !before.contains($0.id) }, loadDelay: loadDelay)
    }

    /// The message's page is on the screen with its real height.
    func wasDrawn(_ id: MessageID) {
        drawn.insert(id)
        // A body that came late: its height is already in the view.
        if isSettled, isPinned, id != openID { layoutNow?() }
        guard !isSettled, let openID, expanded.union([openID]).isSubset(of: drawn) else { return }
        // One more frame for the last height to get into the layout.
        settle(after: .milliseconds(30))
    }

    private func settle(after delay: Duration) {
        settling?.cancel()
        settling = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.isSettled = true
            self.layoutNow?()
            if self.unpinsWhenSettled { self.isPinned = false }
        }
    }

    private func open(_ messages: [ConversationMessage], loadDelay: Duration = .zero) {
        for message in messages where !message.row.isDraft {
            load(message.id, loadDelay: loadDelay)
            expanded.insert(message.id)
        }
    }

    func cancel() {
        observation?.cancel(); observation = nil
        loading?.cancel(); loading = nil
        settling?.cancel(); isSettled = true
        joining?.cancel(); hasCards = true
        for reader in readers.values { reader.cancel() }
    }

    // MARK: - Cards

    func unpin() { if isSettled { isPinned = false } else { unpinsWhenSettled = true } }

    func showEarlier() {
        unpin()
        let before = visibleEarlier.count
        shownEarlier += Self.moreEarlier
        open(Array(visibleEarlier.dropLast(before)))
    }

    func expand(_ id: MessageID) {
        guard id != openID else { return }
        unpin()
        load(id)
        expanded.insert(id)
    }

    func collapse(_ id: MessageID) {
        unpin()
        expanded.remove(id)
        if focusedID != id { close(id) }
    }

    /// The HubSpot panel shows this message. It needs the body too, to log it.
    func focus(_ id: MessageID) {
        let previous = focusedID
        focusedID = id == openID ? nil : id
        if let focusedID { load(focusedID) }
        if let previous, previous != focusedID, !expanded.contains(previous) { close(previous) }
    }

    /// `loadDelay` is about the server only: a body from the database is shown without it.
    private func load(_ id: MessageID, loadDelay: Duration = .zero) {
        guard readers[id] == nil else { return }
        let reader = ReaderModel(store: store, engine: engine, images: images, calendar: calendar, loadDelay: loadDelay)
        reader.darkMode = darkMode
        reader.onMessageGone = { [weak self] in self?.close($0) }
        readers[id] = reader
        reader.show(id)
        reader.followsEarlier = id != messages.first?.id
    }

    private func close(_ id: MessageID) {
        readers.removeValue(forKey: id)?.cancel()
        expanded.remove(id)
        if focusedID == id { focusedID = nil }
    }
}
