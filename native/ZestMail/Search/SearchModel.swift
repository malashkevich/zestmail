import ZestCore
import ZestEngine
import ZestSearch
import ZestStore
import Foundation
import Observation

/// A result row: a conversation represented by its best message.
struct SearchHit: Identifiable, Equatable {
    var row: MessageRow
    /// The other found messages of the same conversation, newest first.
    var others: [MessageRow]
    var section: SearchResultRow.Section
    /// The query words are only in the message text: they are not visible in the row.
    var isInText: Bool
    var id: MessageID { row.id }
}

/// Search: at once in the local database, then on the server for messages that are not on this Mac yet.
///
/// FTS5 selects the candidates (`Store.searchCandidates`), `arrangeSearchResults` does the exact address check
/// and the ordering. The results are live: the observation goes on until the query changes. The engine puts
/// messages from the server into the database, and they get here through the same observation.
///
/// A name in the text does not turn into a filter by itself: people are offered as suggestions, and the filter
/// appears only when a person is chosen. Otherwise some messages would silently disappear.
@Observable @MainActor
final class SearchModel {
    /// The chosen person.
    struct Person: Equatable {
        var address: EmailAddress
        var role: ParticipantRole = .with
    }

    /// Where to search.
    struct Scope: Equatable {
        /// nil means all mail except Trash and Junk.
        var mailbox: MailboxID?
        var role: MailboxRole?
        var title = "All Mail"
    }

    enum ServerState: Equatable {
        /// The query is too short, no server search.
        case idle
        case searching
        /// Not everything is shown: older messages come next.
        case more
        case complete
        case failed(String)
    }

    /// The text in the search field. If it is empty (or only spaces) and there is no person, search is off and
    /// the list shows the container.
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            areSuggestionsDismissed = false
            inputChanged()
        }
    }
    private(set) var person: Person?
    private(set) var scope = Scope()

    /// The previous results stay here until the new ones arrive, so that the list does not flicker on every
    /// letter.
    private(set) var results: [SearchHit] = [] {
        didSet { if results != oldValue { onResultsChanged(oldValue) } }
    }
    /// The results before the change.
    @ObservationIgnored var onResultsChanged: ([SearchHit]) -> Void = { _ in }
    /// The search has begun or ended.
    @ObservationIgnored var onActiveChanged: () -> Void = {}
    @ObservationIgnored private var wasActive = false
    /// Rows whose other messages of the conversation are shown.
    private(set) var expanded: Set<MessageID> = []
    /// The first search for a new query is running (no results yet).
    private(set) var isSearching = false
    private(set) var serverState = ServerState.idle
    /// The query words for highlighting in rows.
    private(set) var highlightTerms: [String] = []
    /// The operators in the text. The one being typed is here once it means something.
    private(set) var filters: [SearchFilter] = []
    /// Nothing to search for yet: "from:".
    private(set) var isIncomplete = false

    /// Ways to finish the operator being typed. They come before the people.
    private(set) var completions: [SearchCompletion] = []
    /// People suggestions above the results.
    private(set) var suggestions: [PersonSuggestion] = []
    /// The line chosen with the arrow keys: among the recent searches, or among the completions and then the people.
    private(set) var highlightedSuggestion: Int?
    /// The suggestions were closed: they don't come back until the next letter.
    private var areSuggestionsDismissed = false
    /// The cursor is in the search field. Reported by the view.
    var isFieldFocused = false {
        didSet {
            guard isFieldFocused != oldValue else { return }
            if isFieldFocused, !isActive { areSuggestionsDismissed = false }
            if !isActive { highlightedSuggestion = nil }
        }
    }
    /// What was searched for in this mailbox, newest first.
    private(set) var recents: [String]
    /// Folders and labels for `in:`. Set by the session.
    @ObservationIgnored var containers: () -> [SearchContainer<MailboxID>] = { [] }

    private let store: Store
    private let engine: SyncEngine
    private let account: AccountID
    private let directory: PeopleDirectory
    /// "me" in `to:me`.
    private let owner: String
    private let settings: MailboxSettings

    /// The query the tasks are working for. nil means search is off.
    @ObservationIgnored private var current: Request?
    @ObservationIgnored private var localTask: Task<Void, Never>?
    @ObservationIgnored private var serverTask: Task<Void, Never>?
    @ObservationIgnored private var suggestionTask: Task<Void, Never>?
    /// What the server found for the current query and the place to continue from.
    @ObservationIgnored private var serverIDs: [MessageID] = []
    @ObservationIgnored private var serverPosition: ServerSearchPage.Position?
    #if DEBUG
    /// From a key press to ready suggestions.
    @ObservationIgnored private(set) var debugSuggestionTime: Duration?
    #endif

    private struct Request: Equatable {
        /// Without the operators themselves: their places in the text do not change the results.
        var query: SearchQuery
        var mailbox: MailboxID?
        /// Containers named by `in:`.
        var mailboxes: [MailboxID] = []
        var excludedMailboxes: [MailboxID] = []
        /// `in:` names a container there isn't.
        var isImpossible = false

        /// Operators alone, without words.
        var isFilterOnly: Bool { !query.conditions.isEmpty || !mailboxes.isEmpty || !excludedMailboxes.isEmpty }
    }

    private static let recentLimit = 10
    /// Without words there is no ranking, only dates: more of the newest are looked at.
    private static let unrankedCount = 500

    /// The pause in typing after which the search starts. The first letter is searched at once.
    private static let typingDelay = Duration.milliseconds(150)
    /// The pause is longer for the server: every request spends quota.
    private static let serverDelay = Duration.milliseconds(600)
    /// How many pages in a row to look through if all messages on them are already in the database.
    private static let knownPageLimit = 4

    init(store: Store, engine: SyncEngine, account: AccountID, directory: PeopleDirectory, owner: String, settings: MailboxSettings) {
        self.store = store
        self.engine = engine
        self.account = account
        self.directory = directory
        self.owner = owner
        self.settings = settings
        recents = settings.strings(.recentSearches)
    }

    var isActive: Bool { person != nil || !query.allSatisfy(\.isWhitespace) }
    var displayOrder: [MessageID] { results.flatMap { [$0.id] + (expanded.contains($0.id) ? $0.others.map(\.id) : []) } }
    func row(for id: MessageID) -> MessageRow? {
        for hit in results {
            if hit.id == id { return hit.row }
            if let row = hit.others.first(where: { $0.id == id }) { return row }
        }
        return nil
    }

    // MARK: - Query

    func clear() {
        person = nil
        scope = Scope()
        if query.isEmpty { inputChanged() } else { query = "" }
    }

    /// Search for this person's messages. `rest` stays in the field.
    func choose(_ suggestion: PersonSuggestion) {
        person = Person(address: suggestion.person)
        if query == suggestion.rest { inputChanged() } else { query = suggestion.rest }
    }

    func setRole(_ role: ParticipantRole) {
        guard person != nil, person?.role != role else { return }
        person?.role = role
        inputChanged()
    }

    func removePerson() {
        guard person != nil else { return }
        person = nil
        inputChanged()
    }

    func setScope(_ scope: Scope) {
        guard scope != self.scope else { return }
        self.scope = scope
        inputChanged()
    }

    func toggleExpanded(_ id: MessageID) {
        if expanded.remove(id) == nil { expanded.insert(id) }
    }

    /// Stop the search. What has been found stays.
    func cancel() {
        for task in [localTask, serverTask, suggestionTask] { task?.cancel() }
        current = nil
        isSearching = false
    }

    private func inputChanged() {
        // A mailbox that is not on the screen may get new text too: the ranges in the old filters are of the old text.
        filters = []
        if isActive != wasActive {
            wasActive = isActive
            onActiveChanged()
        }
        updateSuggestions()
        guard isActive else {
            cancel()
            highlightTerms = []
            isIncomplete = false
            serverState = .idle
            results = []
            expanded = []
            return
        }
        let filter = person.map { ParticipantFilter(email: $0.address.email, role: $0.role) }
        let request = makeRequest(SearchQuery(query, participant: filter, syntax: [.phrases, .operators], me: owner))
        // An extra space does not change the query.
        guard request != current else { return }
        let isTyping = current != nil && request.query.participant == current?.query.participant && request.mailbox == current?.mailbox
        localTask?.cancel()
        serverTask?.cancel()
        current = request
        serverIDs = []
        serverPosition = nil
        serverState = .idle
        expanded = []
        highlightTerms = request.query.highlightTerms
        isIncomplete = request.query.isEmpty && !request.isFilterOnly && !request.isImpossible
        isSearching = results.isEmpty
        searchLocally(request, delay: isTyping ? Self.typingDelay : .zero)
        if Self.isWorthAskingServer(request) { searchServer(request, delay: Self.serverDelay) }
    }

    private func makeRequest(_ parsed: SearchQuery) -> Request {
        let known = containers()
        var parsed = parsed, request = Request(query: parsed, mailbox: scope.mailbox)
        for item in parsed.operators {
            let isBeingTyped = item.range.upperBound == query.endIndex
            guard case let .container(name, isNegated) = item.meaning else {
                if item.meaning != .unfinished || !isBeingTyped { filters.append(SearchFilter(item, container: nil)) }
                continue
            }
            let found = SearchContainer.find(name, in: known)
            // All mail is where the search looks anyway.
            if found?.role == .all || found == nil && ["all", "anywhere"].contains(name.lowercased()) {
                filters.append(SearchFilter(item, container: SidebarModel.title(for: .all)))
                if isNegated { request.isImpossible = true }
                continue
            }
            guard let found else {
                if !isBeingTyped {
                    filters.append(SearchFilter(item, container: nil))
                    // Nothing is outside a folder that does not exist.
                    if !isNegated { request.isImpossible = true }
                }
                continue
            }
            filters.append(SearchFilter(item, container: found.title))
            if isNegated { request.excludedMailboxes.append(found.id) } else { request.mailboxes.append(found.id) }
        }
        parsed.operators = []
        request.query = parsed
        return request
    }

    /// Takes the operator out of the text.
    func remove(_ filter: SearchFilter) {
        guard filters.contains(filter) else { return }
        query = SearchQuery.removing(filter.item, from: query)
    }

    /// For one or two letters the server would find just anything.
    private static func isWorthAskingServer(_ request: Request) -> Bool {
        let query = request.query
        if request.isImpossible { return false }
        if query.participant != nil || !request.mailboxes.isEmpty { return true }
        // "Without this word" alone is nearly the whole mailbox.
        if query.conditions.contains(where: { if case .text = $0.test { false } else { true } }) { return true }
        guard case .match = FullTextQuery(query) else { return false }
        return query.terms.contains { $0.count >= 3 }
    }

    // MARK: - Database

    private func searchLocally(_ request: Request, delay: Duration) {
        let expression: String?
        switch FullTextQuery(request.query) {
        case .match(let text) where !request.isImpossible: expression = text
        case .unconstrained where request.isFilterOnly && !request.isImpossible: expression = nil
        default:
            // Only a quote or "!!!" was typed, or nothing can be found.
            results = []
            isSearching = false
            return
        }
        let limits = SearchLimits(mailboxes: request.mailboxes, excludedMailboxes: request.excludedMailboxes, conditions: request.query.conditions,
                                  trustsServerFilenames: engine.capabilities.searchesFilenames)
        let found = store.searchCandidates(expression: expression, address: request.query.participant.map(SearchAddress.init),
                                           weights: .search, in: account, mailbox: request.mailbox, limits: limits, including: serverIDs,
                                           recent: expression == nil ? Self.unrankedCount : 200)
        let people = directory.people
        localTask?.cancel()
        localTask = Task { [weak self] in
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                for try await candidates in found.values {
                    let hits = await Self.arrange(candidates, query: request.query, people: people)
                    guard let self, !Task.isCancelled else { return }
                    if self.results != hits { self.results = hits }
                    self.isSearching = false
                }
            } catch {
                // The database did not accept the expression or cannot be read: show empty results.
                guard let self, !Task.isCancelled else { return }
                self.results = []
                self.isSearching = false
            }
        }
    }

    /// Off the main thread. ZestSearch tells messages apart by string ids, local ones are enough for it.
    @concurrent
    private nonisolated static func arrange(_ found: SearchCandidates, query: SearchQuery, people: [MailPerson]) async -> [SearchHit] {
        var rows: [RemoteMessageID: MessageRow] = [:]
        let messages = found.messages.map { candidate in
            let row = candidate.row
            let id = RemoteMessageID(String(row.id.rawValue))
            rows[id] = row
            return SearchableMessage(id: id, threadID: row.threadID.map { RemoteThreadID(String($0.rawValue)) },
                                     rfcMessageID: candidate.rfcMessageID, from: row.from, to: row.to, cc: candidate.cc,
                                     subject: row.subject, preview: row.preview, date: row.date)
        }
        return arrangeSearchResults(messages, query: query, containers: found.containers, context: SearchRankingContext(people: people))
            .compactMap { result in
                rows[result.id].map { row in
                    SearchHit(row: row, others: result.matches.filter { $0 != result.id }.compactMap { rows[$0] },
                              section: result.section, isInText: result.isInText)
                }
            }
    }

    // MARK: - Server

    /// The next, older messages from the server, or a retry after an error.
    func searchOlderMail() {
        guard let current, serverState != .searching else { return }
        searchServer(current, delay: .zero)
    }

    /// The network is back.
    func retryIfFailed() {
        if case .failed = serverState { searchOlderMail() }
    }

    private func searchServer(_ request: Request, delay: Duration) {
        serverState = .searching
        serverTask?.cancel()
        let engine = self.engine
        let query = ServerSearch(text: request.query.text,
                                 participant: request.query.participant.map { .init(email: $0.email, role: $0.role) },
                                 mailbox: request.mailbox, conditions: request.query.conditions,
                                 mailboxes: request.mailboxes, excludedMailboxes: request.excludedMailboxes)
        serverTask = Task { [weak self, serverPosition] in
            do {
                try await Task.sleep(for: delay)
                var position = serverPosition
                for _ in 0..<Self.knownPageLimit {
                    let page = try await engine.search(query, from: position)
                    guard let self, !Task.isCancelled else { return }
                    position = page.next
                    self.serverPosition = position
                    self.add(page.messages, request)
                    // All of this was already on the Mac: the user is waiting for older messages.
                    if page.downloaded > 0 || position == nil { break }
                }
                self?.serverState = position == nil ? .complete : .more
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.serverState = .failed(ErrorText.describe(error))
            }
        }
    }

    /// The server may have found a message by text that is not in the database yet, so its finds take part in
    /// the results explicitly.
    private func add(_ ids: [MessageID], _ request: Request) {
        let known = Set(serverIDs)
        let new = ids.filter { !known.contains($0) }
        guard !new.isEmpty else { return }
        serverIDs += new
        searchLocally(request, delay: .zero)
    }

    // MARK: - Suggestions

    var isShowingSuggestions: Bool { !completions.isEmpty || !suggestions.isEmpty }
    /// An empty field offers what was searched for before.
    var isShowingRecents: Bool { !isActive && isFieldFocused && !recents.isEmpty && !areSuggestionsDismissed }
    private var lineCount: Int { isActive ? completions.count + suggestions.count : isShowingRecents ? recents.count : 0 }

    func dismissSuggestions() {
        areSuggestionsDismissed = true
        suggestionTask?.cancel()
        completions = []
        suggestions = []
        highlightedSuggestion = nil
    }

    /// Arrow keys in the search field. false means the suggestions have ended and the results come next.
    func moveSuggestion(_ offset: Int) -> Bool {
        guard lineCount > 0 else { return false }
        let next = (highlightedSuggestion ?? -1) + offset
        guard next < lineCount else { return false }
        highlightedSuggestion = next < 0 ? nil : next
        return true
    }

    /// Return on a line reached with the arrow keys. false: there is none.
    func chooseHighlighted() -> Bool {
        guard let index = highlightedSuggestion, (0..<lineCount).contains(index) else { return false }
        if !isActive {
            choose(recent: recents[index])
        } else if index < completions.count {
            choose(completions[index])
        } else {
            choose(suggestions[index - completions.count])
        }
        return true
    }

    func choose(_ completion: SearchCompletion) { query = completion.text }

    /// Tab finishes the operator: the first offer, or the one reached with the arrow keys.
    func complete() -> Bool {
        guard !completions.isEmpty else { return false }
        choose(completions[highlightedSuggestion.flatMap { completions.indices.contains($0) ? $0 : nil } ?? 0])
        return true
    }

    // MARK: - Recent searches

    func choose(recent text: String) {
        query = text
        dismissSuggestions()
    }

    /// The user has found something, or at least went to look at the results.
    func remember() {
        // The chosen person is written as an operator, so that the text alone is enough to repeat the search.
        let text = ([person.map { "\($0.role.rawValue):\($0.address.email)" }].compactMap { $0 } + query.split(whereSeparator: \.isWhitespace).map(String.init))
            .joined(separator: " ")
        guard text.count > 1, !isIncomplete else { return }
        setRecents([text] + recents.filter { $0.lowercased() != text.lowercased() })
    }

    func removeRecent(_ text: String) { setRecents(recents.filter { $0 != text }) }
    func clearRecents() { setRecents([]) }

    private func setRecents(_ new: [String]) {
        highlightedSuggestion = nil
        recents = Array(new.prefix(Self.recentLimit))
        settings.set(recents, for: .recentSearches)
    }

    /// The directory was updated while the user is typing.
    func directoryChanged() {
        if isFieldFocused, isActive, highlightedSuggestion == nil { updateSuggestions() }
    }

    private func updateSuggestions() {
        suggestionTask?.cancel()
        highlightedSuggestion = nil
        guard !areSuggestionsDismissed, !query.allSatisfy(\.isWhitespace) else {
            completions = []
            suggestions = []
            return
        }
        completions = completeSearch(query, people: directory.people, containers: containers().map { ($0.operatorValue, $0.title) })
        // Choosing a person leaves only the words that are not about them in the field, so it is not for a text with operators.
        guard person == nil, SearchQuery(query, syntax: .operators).operators.isEmpty else {
            suggestions = []
            return
        }
        let people = directory.people, query = self.query
        #if DEBUG
        let started = ContinuousClock.now
        #endif
        suggestionTask = Task { [weak self] in
            let found = await Self.suggest(people, query: query)
            guard let self, !Task.isCancelled else { return }
            if self.suggestions != found { self.suggestions = found }
            #if DEBUG
            self.debugSuggestionTime = ContinuousClock.now - started
            #endif
        }
    }

    @concurrent
    private nonisolated static func suggest(_ people: [MailPerson], query: String) async -> [PersonSuggestion] {
        suggestSearchPeople(people, query: query)
    }
}

private extension SearchAddress {
    init(_ filter: ParticipantFilter) {
        let fields: Set<Field> = switch filter.role {
        case .with: Set(Field.allCases)
        case .from: [.from]
        case .to: [.to]
        case .cc: [.cc]
        }
        self.init(email: filter.email, fields: fields)
    }
}

private extension SearchWeights {
    /// Weights from `FullTextQuery` laid out by index columns.
    static let search: SearchWeights = {
        var weights = SearchWeights()
        for (column, weight) in FullTextQuery.columnWeights {
            switch column {
            case .subject: weights.subject = weight
            case .participants: weights.participants = weight
            case .preview: weights.preview = weight
            case .body: weights.body = weight
            }
        }
        return weights
    }()
}
