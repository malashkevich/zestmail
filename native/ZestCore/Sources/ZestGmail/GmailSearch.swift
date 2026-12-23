import ZestCore
import Foundation

extension GmailBackend {
    /// The page itself costs 5 quota units, but the header of every message missing from the database costs
    /// another 20. 25 messages are at most 505 units of the 6000 per minute: the search runs while the user
    /// types.
    static let searchPageSize = 25

    public func search(_ query: RemoteQuery, page: PageToken?) async throws -> SearchPage {
        let text = GmailSearchQuery.translate(query)
        // Without conditions this would not be a search but a list of all mail
        guard !text.isEmpty else { return SearchPage(ids: []) }
        return try await list(in: query.mailbox, matching: text, before: page, limit: Self.searchPageSize)
    }
}

/// The user's text → the `q` parameter. Gmail operators (from:, -word, OR, parentheses) don't work in the text:
/// `RemoteQuery` is a neutral query, and another backend has no such operators. The container is passed not
/// here but in the labelIds parameter, which needs no label names or quotes.
///
/// Ordinary words go as is, so that Gmail also finds word forms. Quotes are put around the user's phrases and
/// around words Gmail would take for syntax. Gmail help describes no way to escape a quote inside quotes, so
/// the quotes themselves are dropped.
enum GmailSearchQuery {
    static func translate(_ query: RemoteQuery) -> String {
        [query.participant.map(person), translate(query.text)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Curly braces in Gmail mean "any of the conditions".
    private static func person(_ person: RemoteQuery.Participant) -> String {
        let email = person.email.trimmingCharacters(in: .whitespacesAndNewlines)
        // The address is inserted into the query syntax, so an unusual one is searched for as text: the app
        // will do the exact check.
        guard EmailAddress(email: email).isValid, !email.contains(where: { "{}|\"".contains($0) }) else { return translate(email) }
        return switch person.role {
        case .with: "{from:\(email) to:\(email) cc:\(email)}"
        case .from, .to, .cc: "\(person.role.rawValue):\(email)"
        }
    }

    static func translate(_ text: String) -> String {
        var terms: [String] = []
        var current = ""
        var inPhrase = false

        func flush(phrase: Bool) {
            let term = current.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            current = ""
            guard term.contains(where: { $0.isLetter || $0.isNumber || $0.isSymbol }) else { return }
            terms.append(phrase || needsQuotes(term) ? "\"\(term)\"" : term)
        }

        for character in text {
            if ["\"", "“", "”", "„", "«", "»"].contains(character) {
                flush(phrase: inPhrase)
                inPhrase.toggle()
            } else if character.isWhitespace && !inPhrase {
                flush(phrase: false)
            } else {
                current.append(character)
            }
        }
        flush(phrase: inPhrase)
        return terms.joined(separator: " ")
    }

    private static func needsQuotes(_ term: String) -> Bool {
        if ["OR", "AND", "AROUND"].contains(term) { return true }
        if let first = term.first, first == "-" || first == "+" { return true }
        return term.contains { ":(){}|".contains($0) }
    }
}
