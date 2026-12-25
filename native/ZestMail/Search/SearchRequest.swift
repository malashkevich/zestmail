import ZestCore
import ZestSearch
import ZestStore

/// The text of a search with everything in it worked out: the folders it names, the dates. The search field and the splits of
/// Inbox share it, so the same text finds the same.
struct SearchRequest: Equatable {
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
    /// Nothing to search for yet: "from:".
    var isIncomplete: Bool { query.isEmpty && !isFilterOnly && !isImpossible }

    /// - Parameter owner: "me" in `to:me`.
    /// - Parameter isBeingTyped: an operator at the very end is not called wrong yet.
    /// - Returns: the operators too, as the interface shows them.
    @MainActor
    static func make(_ text: String, participant: ParticipantFilter? = nil, mailbox: MailboxID? = nil, owner: String,
                     containers known: [SearchContainer<MailboxID>], isBeingTyped: Bool = false) -> (request: SearchRequest, filters: [SearchFilter]) {
        let parsed = SearchQuery(text, participant: participant, syntax: [.phrases, .operators], me: owner)
        var request = SearchRequest(query: parsed, mailbox: mailbox), filters: [SearchFilter] = []
        for item in parsed.operators {
            let isBeingTyped = isBeingTyped && item.range.upperBound == text.endIndex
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
        request.query.operators = []
        return (request, filters)
    }

    /// For the database; nil: nothing can be found.
    func match(trustsServerFilenames: Bool = false) -> SearchMatch? {
        let expression: String?
        switch FullTextQuery(query) {
        case .match(let text) where !isImpossible: expression = text
        case .unconstrained where isFilterOnly && !isImpossible: expression = nil
        default: return nil
        }
        return SearchMatch(expression: expression, address: query.participant.map(SearchAddress.init),
                           limits: SearchLimits(mailboxes: mailboxes, excludedMailboxes: excludedMailboxes, conditions: query.conditions,
                                                trustsServerFilenames: trustsServerFilenames))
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
