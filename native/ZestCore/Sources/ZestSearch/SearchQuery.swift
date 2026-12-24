import Foundation
import ZestCore

/// A filter by exact address. Checked both after FTS5 and after the server: both find an address inside a name
/// or a longer address.
public struct ParticipantFilter: Sendable, Hashable, Codable {
    public var email: String
    public var role: ParticipantRole
    public init(email: String, role: ParticipantRole = .with) { self.email = email; self.role = role }

    public func matches(_ message: SearchableMessage) -> Bool {
        let key = SearchText.addressKey(email)
        guard !key.isEmpty else { return true }
        let addresses = switch role {
        case .with: message.participants
        case .from: message.from
        case .to: message.to
        case .cc: message.cc
        }
        return addresses.contains { SearchText.addressKey($0.email) == key }
    }
}

/// The parsed search string: one for the local database, the server, ranking and highlighting.
public struct SearchQuery: Sendable, Hashable {
    /// Additions to the basic syntax, where quotes are just separators and `from:` is ordinary text.
    public struct Syntax: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// ""exact phrase"": the words must also be consecutive.
        public static let phrases = Syntax(rawValue: 1)
        /// `from:`, `is:unread`, `before:`, a minus and the rest, see `OperatorReader`.
        public static let operators = Syntax(rawValue: 2)
    }

    /// The text without the recognized person.
    public var text: String
    /// Words for prefix search, highlighting and ranking. They include the words of the phrases too.
    public var terms: [String]
    public var phrases: [String]
    public var participant: ParticipantFilter?
    /// What the operators ask for, without the containers. An exact address after `from:` and the like becomes
    /// `participant`, if it is the only one.
    public var conditions: [SearchCondition] = []
    /// All operators of the text in order, also those that mean nothing yet.
    public var operators: [SearchOperator] = []
    /// A person recognized in the text. The interface shows them and offers to search as text.
    public var intent: MailIntent?

    /// - `participant`: a filter chosen explicitly. With it, a name in the text is not recognized.
    /// - `literal`: "search as text", recognition is off.
    /// - `me`: the address "me" stands for in `from:me`.
    /// - `now`, `calendar`: for dates in the operators.
    public init(_ input: String, people: [MailPerson] = [], participant: ParticipantFilter? = nil,
                literal: Bool = false, syntax: Syntax = [], me: String? = nil, now: Date = Date(), calendar: Calendar = .current) {
        var text = SearchText.trim(input)
        var participant = participant
        if syntax.contains(.operators), !literal {
            let found = OperatorReader(input, me: me, now: now, calendar: calendar)
            operators = found.operators
            text = found.rest
            conditions = Self.joined(found.operators.compactMap { if case .condition(let condition) = $0.meaning { condition } else { nil } })
            if participant == nil, let index = conditions.firstIndex(where: { Self.exactPerson($0) != nil }) {
                participant = Self.exactPerson(conditions.remove(at: index))
            }
        }
        let intent = participant == nil && !literal ? detectMailIntent(people, query: text) : nil
        self.intent = intent
        self.participant = participant ?? intent.map { ParticipantFilter(email: $0.person.email) }
        self.text = intent?.rest ?? text
        terms = searchTerms(self.text)
        phrases = syntax.contains(.phrases) ? Self.extractPhrases(self.text) : []
    }

    /// No words and nothing else to search for.
    public var isEmpty: Bool { terms.isEmpty && participant == nil && conditions.isEmpty && containers.isEmpty }

    /// Names after `in:` and `label:`. The message must be in all of them, or not in those with a minus.
    public var containers: [(name: String, isNegated: Bool)] {
        operators.compactMap { if case let .container(name, isNegated) = $0.meaning { (name, isNegated) } else { nil } }
    }

    /// Words to highlight in a row: those of the text, the subject and the people.
    public var highlightTerms: [String] {
        terms + conditions.filter { !$0.isNegated }.flatMap { condition -> [String] in
            switch condition.test {
            case .subject(let text): searchTerms(text)
            case .person(let names, _): names.filter { !$0.contains("@") }.flatMap { searchTerms($0) }
            default: []
            }
        }
    }

    /// The text without one of its operators.
    public static func removing(_ item: SearchOperator, from input: String) -> String {
        guard item.range.upperBound <= input.endIndex else { return input }
        return [input[..<item.range.lowerBound], input[item.range.upperBound...]].map { SearchText.trim($0) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// A message has one sender: `from:ann from:bob` can only mean either of them. The other operators must all hold.
    private static func joined(_ conditions: [SearchCondition]) -> [SearchCondition] {
        var senders: [String] = [], place: Int?
        var result: [SearchCondition] = []
        for condition in conditions {
            if case let .person(names, .from) = condition.test, !condition.isNegated {
                senders += names.filter { !senders.contains($0) }
                place = place ?? result.count
            } else if !result.contains(condition) {
                result.append(condition)
            }
        }
        if let place { result.insert(SearchCondition(.person(senders, .from)), at: place) }
        return result
    }

    private static func exactPerson(_ condition: SearchCondition) -> ParticipantFilter? {
        guard !condition.isNegated, case let .person(names, role) = condition.test, names.count == 1, EmailSyntax.isEmail(names[0]) else { return nil }
        return ParticipantFilter(email: names[0], role: role)
    }

    /// Pieces in paired quotes with at least two words. An unclosed quote means nothing.
    private static func extractPhrases(_ text: String) -> [String] {
        let pieces = text.split(omittingEmptySubsequences: false) { "\"\u{201C}\u{201D}".contains($0) }
        return pieces.enumerated().compactMap { index, piece in
            guard index % 2 == 1, index < pieces.count - 1, SearchText.tokens(piece).count > 1 else { return nil }
            return SearchText.trim(piece)
        }
    }
}
