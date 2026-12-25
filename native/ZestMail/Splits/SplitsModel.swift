import Foundation
import Observation
import ZestCore
import ZestSearch
import ZestStore

/// Inbox divided into tabs: every split takes the conversations its saved search finds, and the main tab has the rest.
///
/// What the queries mean is worked out here and looked up in the database (`Store.inboxTabs`) at every change of the mail. The
/// list then asks only for the messages of the tab on the screen.
@Observable @MainActor
final class SplitsModel {
    static let mainTitle = "Main"

    /// From left to right.
    private(set) var splits: [InboxSplit] = []
    /// The tab on the screen; nil: the main one.
    private(set) var selected: SplitID?
    /// What is in every tab. nil until it is known for the first time, and while there are no splits.
    private(set) var tabs: InboxTabs?
    /// Why a split finds nothing or not what it says.
    private(set) var problems: [SplitID: String] = [:]
    /// The editor over the main window.
    var editing: InboxSplit?
    /// Waiting for the user to agree.
    var deletion: InboxSplit?

    /// The list has other messages to show.
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored var onProblem: (String) -> Void = { _ in }
    /// Folders and labels for `in:`, Inbox among them. Set by the session.
    @ObservationIgnored var containers: () -> [SearchContainer<MailboxID>] = { [] }

    private let store: Store
    let account: AccountID
    let owner: String
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var tabsTask: Task<Void, Never>?
    @ObservationIgnored private var query: StoreQuery<InboxTabs>?
    @ObservationIgnored private var source: Source?
    #if DEBUG
    /// How long the last full look through Inbox took.
    @ObservationIgnored private(set) var debugTime: Duration?
    #endif

    private struct Source: Equatable {
        var inbox: MailboxID
        var rules: [SplitRule]
    }

    init(store: Store, account: AccountID, owner: String) { self.store = store; self.account = account; self.owner = owner }

    func start() {
        guard task == nil else { return }
        let query = store.splits(of: account)
        // The first read is immediate: the tabs are there in the first frame.
        if let splits = try? query.fetchNow() { apply(splits) }
        task = Task { [weak self] in
            do {
                for try await splits in query.values {
                    guard let self, !Task.isCancelled else { return }
                    self.apply(splits)
                }
            } catch {}
        }
    }

    func cancel() {
        task?.cancel()
        tabsTask?.cancel()
    }

    /// After signing in again. The splits may not have been read yet.
    func resume(from previous: SplitsModel) {
        if splits.isEmpty, let splits = try? store.splits(of: account).fetchNow() { apply(splits) }
        select(previous.selected)
    }

    var isDivided: Bool { !splits.isEmpty }
    /// Main first.
    var order: [SplitID?] { [nil] + splits.map(\.id) }
    func split(_ id: SplitID?) -> InboxSplit? { id.flatMap { id in splits.first { $0.id == id } } }
    func title(of id: SplitID?) -> String { split(id)?.name ?? Self.mainTitle }
    func unreadCount(of id: SplitID?) -> Int { tab(id)?.unread.count ?? 0 }

    /// nil: not known yet.
    func tab(_ id: SplitID?) -> InboxTab? {
        guard let id else { return tabs?.main }
        return tabs?.splits[id]
    }

    func select(_ id: SplitID?) { selected = split(id)?.id }

    // MARK: - What is where

    private func apply(_ splits: [InboxSplit]) {
        guard splits != self.splits else { return }
        self.splits = splits
        if split(selected) == nil { selected = nil }
        refresh()
        onChange()
    }

    /// Works the queries out anew: the folders they name may have changed, and "7d" is another day tomorrow.
    func refresh() {
        let known = containers()
        var rules: [SplitRule] = [], problems: [SplitID: String] = [:]
        for split in splits {
            let (request, filters) = SearchRequest.make(split.query, owner: owner, containers: known)
            rules.append(SplitRule(id: split.id, match: request.match(), keepsInMain: split.keepsInMain))
            problems[split.id] = filters.lazy.compactMap(\.problem).first
        }
        if problems != self.problems { self.problems = problems }
        let inbox = known.first { $0.role == .inbox }?.id
        let source = rules.isEmpty ? nil : inbox.map { Source(inbox: $0, rules: rules) }
        guard source != self.source else { return }
        self.source = source
        tabsTask?.cancel()
        guard let source else {
            query = nil
            tabs = nil
            return
        }
        let query = store.inboxTabs(in: source.inbox, of: account, rules: source.rules)
        self.query = query
        tabsTask = Task { [weak self] in
            do {
                for try await tabs in query.values {
                    guard let self, !Task.isCancelled else { return }
                    self.apply(tabs)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.onProblem("Couldn’t divide Inbox. \(ErrorText.describe(error))")
            }
        }
    }

    private func apply(_ tabs: InboxTabs) {
        guard tabs != self.tabs else { return }
        self.tabs = tabs
        onChange()
    }

    /// Looks through Inbox now, without waiting for the observation to notice new mail.
    func update() async {
        guard let query else { return }
        #if DEBUG
        let started = ContinuousClock.now
        #endif
        guard let tabs = try? await query.fetch(), self.query != nil, source?.rules.map(\.id) == splits.map(\.id) else { return }
        #if DEBUG
        debugTime = ContinuousClock.now - started
        #endif
        apply(tabs)
    }

    /// The first split that has any of these messages; nil: they are in the main tab.
    func place(of messages: some Collection<MessageID>) -> SplitID? { tabs?.split(of: messages) }

    /// Those of the conversations back at the top of Inbox that belong to the tab on the screen. A sent message nobody has
    /// replied to is not in Inbox, so no split looks for it: it is in the main tab.
    func returnedHere(_ returned: [ReturnedConversation]) -> [ReturnedConversation] {
        guard isDivided else { return returned }
        return returned.filter { conversation in
            let place = place(of: conversation.rows.map(\.id))
            return place == selected || selected == nil && split(place)?.keepsInMain == true
        }
    }

    /// Those of the messages that came to a split the user does not want to hear about.
    func silenced(_ ids: [MessageID]) async -> Set<MessageID> {
        let silent = splits.filter { !$0.notifies }.map(\.id)
        // Asked right after the messages have come: the observation may not have seen them.
        guard !silent.isEmpty, let tabs = try? await query?.fetch() else { return [] }
        return Set(ids).intersection(silent.flatMap { tabs.splits[$0]?.messages ?? [] })
    }

    // MARK: - Changes

    /// - Returns: the new split, already among the others.
    @discardableResult
    func add(_ split: InboxSplit) async -> SplitID? {
        var id: SplitID?
        await change { id = try await $0.addSplit(split, account: $1) }
        return id
    }

    func save(_ split: InboxSplit) async { await change { try await $0.updateSplit(split, account: $1) } }
    func remove(_ id: SplitID) { Task { await change { try await $0.removeSplit(id, account: $1) } } }

    /// Puts the split in the place of another one.
    func move(_ id: SplitID, to other: SplitID) {
        guard id != other, let from = splits.firstIndex(where: { $0.id == id }), let to = splits.firstIndex(where: { $0.id == other }) else { return }
        move(from: from, to: to)
    }

    func canMove(_ id: SplitID, by offset: Int) -> Bool {
        splits.firstIndex { $0.id == id }.map { splits.indices.contains($0 + offset) } ?? false
    }

    func move(_ id: SplitID, by offset: Int) {
        guard canMove(id, by: offset), let from = splits.firstIndex(where: { $0.id == id }) else { return }
        move(from: from, to: from + offset)
    }

    private func move(from: Int, to: Int) {
        var new = splits
        new.insert(new.remove(at: from), at: to)
        let ids = new.map(\.id)
        Task { await change { try await $0.orderSplits(ids, account: $1) } }
    }

    private func change(_ work: (Store, AccountID) async throws -> Void) async {
        do {
            try await work(store, account)
            apply(try await store.splits(of: account).fetch())
        } catch {
            onProblem(ErrorText.describe(error))
        }
    }
}

// MARK: - The look

extension InboxSplit {
    /// What a split can be marked with.
    static let icons = ["star", "person.2", "newspaper", "calendar", "paperclip", "bell", "cart", "creditcard", "briefcase", "house", "airplane", "heart", "bolt", "book"]

    /// An unknown one may come from a newer version.
    var symbol: String? { icon.flatMap { Self.icons.contains($0) ? $0 : nil } }
}
