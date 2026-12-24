import Foundation
import ZestCore

/// An expression for `message_fts MATCH ?` that gives the same candidates as `MailIndex`.
///
/// Requirements for the store:
/// - columns `subject`, `participants`, `preview`, `body_text`, tokenizer `unicode61`;
/// - text goes through `SearchText.fold` before being written. Without it "отчет" would not find "отчёт":
///   `remove_diacritics` of `unicode61` is meant for Latin;
/// - `participants` holds the names and addresses from From, To and Cc.
public enum FullTextQuery: Sendable, Equatable {
    /// No conditions: show the most recent messages without touching FTS.
    case unconstrained
    /// There is a query but it has no words ("!!!"): the result is empty.
    case nothing
    case match(String)

    public enum Column: String, Sendable, CaseIterable {
        case subject, participants, preview, body = "body_text"
    }

    /// Each word is the beginning of a word in any column, phrases are consecutive words.
    ///
    /// An address is selected approximately, as a phrase in `participants`: `ParticipantFilter.matches` (or a
    /// join with the address table) must check the role and the exact match.
    public init(_ query: SearchQuery) {
        self.init(terms: query.terms, phrases: query.phrases, participant: query.participant?.email, conditions: query.conditions)
    }

    /// - Parameter conditions: those the index can narrow down. The store checks all of them in any case.
    public init(terms: [String], phrases: [String] = [], participant: String? = nil, conditions narrowing: [SearchCondition] = []) {
        var seen = Set<String>()
        let words = SearchText.tokens(terms.joined(separator: " ")).filter { seen.insert($0).inserted }
        if !terms.isEmpty, words.isEmpty { self = .nothing; return }

        var conditions = words.map { Self.quote($0) + "*" }
        conditions += phrases.map { SearchText.tokens($0) }.filter { $0.count > 1 }
            .map { Self.quote($0.joined(separator: " ")) }
        if let participant, !participant.isEmpty {
            let address = SearchText.tokens(participant)
            guard !address.isEmpty else { self = .nothing; return }
            conditions.append("\(Column.participants.rawValue) : \(Self.quote(address.joined(separator: " ")))")
        }
        for condition in narrowing where !condition.isNegated {
            switch condition.test {
            case .subject(let text): if let part = Self.beginning(text, in: .subject) { conditions.append(part) }
            case .person(let names, _):
                let parts = names.map { Self.beginning($0, in: .participants) }
                guard parts.allSatisfy({ $0 != nil }), !parts.isEmpty else { continue }
                let any = parts.compactMap { $0 }.joined(separator: " OR ")
                conditions.append(parts.count == 1 ? any : "(\(any))")
            default: break
            }
        }
        self = conditions.isEmpty ? .unconstrained : .match(conditions.joined(separator: " AND "))
    }

    /// Consecutive words, the last one by its beginning. nil: the index cannot be asked, because Chinese and Japanese
    /// have no spaces and a word may be in the middle of what the index takes for one.
    private static func beginning(_ text: String, in column: Column) -> String? {
        let words = SearchText.tokens(text)
        guard !words.isEmpty, !text.unicodeScalars.contains(where: { $0.value >= 0x2E80 }) else { return nil }
        return "\(column.rawValue) : \(quote(words.joined(separator: " ")))*"
    }

    /// An FTS5 string: inside quotes AND, OR, NOT and NEAR are ordinary words, and a quote inside is doubled.
    static func quote(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Column weights for `bm25()`. Subject, participants and preview come from `SearchFieldWeight`; direct
    /// participants and copies share one column in FTS5. The reference implementation does not rank the body;
    /// here it gets a small weight so that candidate selection does not put such messages in random order.
    ///
    /// `bm25()` is good only for selection: its k1 and b are shared and there are no personal signals.
    /// `searchThreads` determines the final order.
    public static let columnWeights: [(column: Column, weight: Double)] = [
        (.subject, SearchFieldWeight.subject.weight),
        (.participants, SearchFieldWeight.direct.weight),
        (.preview, SearchFieldWeight.preview.weight),
        (.body, 0.5),
    ]

    /// An expression for `ORDER BY`: the smaller, the better the match.
    public static func rankExpression(table: String = "message_fts") -> String {
        "bm25(\(table), " + columnWeights.map { String($0.weight) }.joined(separator: ", ") + ")"
    }
}
