import Foundation
import ZestCore

/// A result row: one per conversation.
public struct SearchResultRow: Sendable, Hashable {
    public enum Section: Sendable, Hashable, CaseIterable {
        /// Up to three best matches, outside the date order.
        case top
        case other
        /// A person was searched for, and here they are only in copy.
        case copyOnly
    }
    /// The message that opens: the best match, not the last message of the conversation.
    public var id: RemoteMessageID
    /// All found messages of the conversation, including `id`, newest first.
    public var matches: [RemoteMessageID]
    public var section: Section
    /// The subject, participants and preview don't have all the words: the message text matched.
    public var isInText: Bool
}

/// The exact check of FTS5 candidates and the final order.
///
/// `searchThreads` sets the order: up to three best conversations, then by date. A query of a single person is
/// sorted only by date: all their messages fit equally. Messages where they are only in copy go last.
public func arrangeSearchResults(_ candidates: [SearchableMessage], query: SearchQuery, containers: ContainerKind,
                                 context: SearchRankingContext = SearchRankingContext()) -> [SearchResultRow] {
    let messages = query.participant.map { filter in candidates.filter(filter.matches) } ?? candidates
    let threads = searchThreads(messages, terms: query.terms, participant: query.participant?.email,
                                order: query.terms.isEmpty ? .newest : .relevance, containers: containers, context: context)
    let person = query.participant.flatMap { $0.role == .with ? SearchText.addressKey($0.email) : nil }
    func isDirect(_ message: SearchableMessage) -> Bool {
        person.map { key in message.directParticipants.contains { SearchText.addressKey($0.email) == key } } ?? true
    }
    let matcher = MailMatcher(terms: query.terms)

    let rows = threads.map { thread -> SearchResultRow in
        let direct = thread.matches.first(where: isDirect)
        // Without words, a conversation opens at the last message of the person themselves, not at one where
        // they are in copy.
        let message = query.terms.isEmpty ? direct ?? thread.message : thread.message
        return SearchResultRow(id: message.id, matches: thread.matches.map(\.id),
                               section: direct == nil ? .copyOnly : thread.isTop ? .top : .other,
                               isInText: !query.terms.isEmpty && !matcher.matches(message))
    }
    return SearchResultRow.Section.allCases.flatMap { section in rows.filter { $0.section == section } }
}
