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
        guard !text.isEmpty || !query.mailboxes.isEmpty else { return SearchPage(ids: []) }
        return try await list(in: query.places, matching: text.isEmpty ? nil : text, before: page, limit: Self.searchPageSize)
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
        ([query.participant.map(person), translate(query.text)] + query.conditions.map(condition) + query.excludedMailboxes.map(excluded))
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Operators from https://support.google.com/mail/answer/7190. nil: nothing sensible is left of the condition.
    private static func condition(_ condition: SearchCondition) -> String? {
        let minus = condition.isNegated ? "-" : ""
        switch condition.test {
        case let .person(names, role):
            let roles: [ParticipantRole] = role == .with ? [.from, .to, .cc] : [role]
            let terms = roles.flatMap { role in names.compactMap(value).map { "\(role.rawValue):\($0)" } }
            if terms.isEmpty { return nil }
            // "None of them" is each of them with a minus.
            if condition.isNegated { return terms.map { minus + $0 }.joined(separator: " ") }
            return terms.count == 1 ? terms[0] : "{\(terms.joined(separator: " "))}"
        case .subject(let text): return value(text).map { "\(minus)subject:\($0)" }
        case .text(let text): return value(text).map { minus + $0 }
        case .filename(let text): return value(text).map { "\(minus)filename:\($0)" }
        case .local: return nil
        case .hasAttachment: return minus + "has:attachment"
        case .isUnread: return condition.isNegated ? "is:read" : "is:unread"
        case .isFlagged: return minus + "is:starred"
        case let .date(from, until):
            // In seconds: a date would be midnight in California. A second more, because it is not documented whether
            // "after" includes the moment itself.
            let after = from.map { Int($0.timeIntervalSince1970.rounded(.down)) }, before = until.map { Int($0.timeIntervalSince1970.rounded(.up)) }
            if condition.isNegated {
                let terms = [after.map { "before:\($0 + 1)" }, before.map { "after:\($0 - 1)" }].compactMap { $0 }
                return terms.count > 1 ? "{\(terms.joined(separator: " "))}" : terms.first
            }
            return [after.map { "after:\($0 - 1)" }, before.map { "before:\($0 + 1)" }].compactMap { $0 }.joined(separator: " ")
        }
    }

    /// The value of an operator: without anything that could end it, in quotes if there is more than one word.
    private static func value(_ text: String) -> String? {
        let clean = String(text.map { "\"“”„«»(){}|:".contains($0) ? " " : $0 }).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard clean.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return clean.contains(" ") || needsQuotes(clean) ? "\"\(clean)\"" : clean
    }

    /// Labels are excluded by name, and a query has only their ids. The system ones are known; the rest the app filters
    /// by itself.
    private static func excluded(_ mailbox: RemoteMailboxID) -> String? {
        let names = ["INBOX": "in:inbox", "SENT": "in:sent", "DRAFT": "in:drafts", "STARRED": "is:starred"]
        return names[mailbox.rawValue].map { "-" + $0 }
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
