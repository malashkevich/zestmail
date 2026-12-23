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
        /// `with:`, `from:`, `to:`, `cc:` with a full address. An incomplete address stays text.
        public static let operators = Syntax(rawValue: 2)
    }

    /// The text without the recognized person.
    public var text: String
    /// Words for prefix search, highlighting and ranking. They include the words of the phrases too.
    public var terms: [String]
    public var phrases: [String]
    public var participant: ParticipantFilter?
    /// A person recognized in the text. The interface shows them and offers to search as text.
    public var intent: MailIntent?

    /// - `participant`: a filter chosen explicitly. With it, a name in the text is not recognized.
    /// - `literal`: "search as text", recognition is off.
    public init(_ input: String, people: [MailPerson] = [], participant: ParticipantFilter? = nil,
                literal: Bool = false, syntax: Syntax = []) {
        var text = SearchText.trim(input)
        var participant = participant
        if syntax.contains(.operators), participant == nil, !literal, let found = Self.extractOperator(text) {
            participant = found.filter
            text = found.rest
        }
        let intent = participant == nil && !literal ? detectMailIntent(people, query: text) : nil
        self.intent = intent
        self.participant = participant ?? intent.map { ParticipantFilter(email: $0.person.email) }
        self.text = intent?.rest ?? text
        terms = searchTerms(self.text)
        phrases = syntax.contains(.phrases) ? Self.extractPhrases(self.text) : []
    }

    /// No words and no person: nothing to search for.
    public var isEmpty: Bool { terms.isEmpty && participant == nil }

    /// The first operator with a full address; the rest of the text is kept.
    private static func extractOperator(_ text: String) -> (filter: ParticipantFilter, rest: String)? {
        let words = text.unicodeScalars.split(whereSeparator: SearchText.isWhitespace).map { String($0) }
        for (index, word) in words.enumerated() {
            guard let colon = word.firstIndex(of: ":"),
                  let role = ParticipantRole(rawValue: word[..<colon].lowercased()) else { continue }
            let email = String(word[word.index(after: colon)...])
            guard EmailSyntax.isEmail(email) else { continue }
            var rest = words
            rest.remove(at: index)
            return (ParticipantFilter(email: email, role: role), rest.joined(separator: " "))
        }
        return nil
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
