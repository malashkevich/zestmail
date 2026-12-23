import Foundation
import ZestCore

/// What besides the message text affects the order of results.
public struct SearchRankingContext: Sendable {
    public var people: [MailPerson]
    /// How many times the user opened results with this address. The key is the address in lowercase.
    public var selections: [String: Int]
    /// Closeness in meaning from 0 to 1. See `relatedMail`.
    public var semantic: [RemoteMessageID: Double]
    public var now: Date

    public init(people: [MailPerson] = [], selections: [String: Int] = [:],
                semantic: [RemoteMessageID: Double] = [:], now: Date = Date()) {
        self.people = people; self.selections = selections; self.semantic = semantic; self.now = now
    }
}

/// BM25F: the field weight and the strength of normalization by its length.
public struct SearchFieldWeight: Sendable, Equatable {
    public var weight: Double
    public var lengthNormalization: Double

    public static let subject = Self(weight: 5, lengthNormalization: 0.45)
    /// The sender and the direct recipients.
    public static let direct = Self(weight: 4, lengthNormalization: 0.25)
    public static let copy = Self(weight: 2, lengthNormalization: 0.35)
    public static let preview = Self(weight: 1, lengthNormalization: 0.7)

    static let all = [subject, direct, copy, preview]
    /// Saturation of repeated words.
    static let saturation = 1.2
}

private func clamp(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : 0 }

/// A bonus for the relationship with the correspondent, at most 0.16. The volume of incoming mail alone gives
/// newsletters nothing.
private struct Relationship {
    let people: [String: MailPerson]
    let context: SearchRankingContext

    init(_ context: SearchRankingContext) {
        self.context = context
        people = Dictionary(context.people.map { ($0.key, $0) }, uniquingKeysWith: { $1 })
    }

    func affinity(_ address: EmailAddress) -> Double {
        let key = SearchText.lowercase(address.email)
        let person = people[key]
        if person?.isSelf == true { return 0 }
        let clicks = Double(context.selections[key] ?? 0)
        let selected = 0.06 * clamp(clicks / (clicks + 3))
        guard let person, person.sent > 0 else { return selected }
        let age = person.lastSent.map { max(0, context.now.timeIntervalSince($0)) / 86_400 } ?? .infinity
        let recent = clamp(pow(2, -age / 90))
        return selected + 0.04 * Double(person.sent) / Double(person.sent + 5)
            + 0.03 * recent + (person.received > 0 ? 0.03 : 0)
    }
}

/// Message scores in the same order. The statistics are computed over the candidates passed in, not the whole
/// mailbox.
func rankMessages(_ messages: [SearchableMessage], terms: [String], participant: String?,
                  context: SearchRankingContext) -> [Double] {
    struct Document {
        var lengths: [Double]
        /// counts[field][word]
        var counts: [[Int]]
        var personal: Double
        var base: Double
    }

    let who = participant.map(SearchText.addressKey) ?? ""
    let phrase = foldTrimmed(terms.joined(separator: " "))
    let needles = terms.map { WordStart(folded: foldTrimmed($0)) }
    let relationship = Relationship(context)
    let fieldCount = SearchFieldWeight.all.count
    var totals = [Double](repeating: 0, count: fieldCount)
    var frequency = [Int](repeating: 0, count: needles.count)

    let documents = messages.map { message -> Document in
        let direct = message.directParticipants
        let role = !who.isEmpty && direct.contains { SearchText.lowercase($0.email) == who } ? 0.35 : 0
        let semantic = clamp(context.semantic[message.id] ?? 0)
        let personal = direct.reduce(0) { max($0, relationship.affinity($1)) }
        let exact: Double = if phrase.isEmpty {
            0
        } else if direct.contains(where: { SearchText.lowercase($0.email) == phrase || foldTrimmed($0.name ?? "") == phrase }) {
            0.65
        } else {
            foldTrimmed(message.subject) == phrase ? 0.3 : 0
        }

        var lengths = [Double](repeating: 0, count: fieldCount)
        var counts = [[Int]](repeating: [], count: fieldCount)
        if !needles.isEmpty {
            let fields = [message.subject, joined(direct), joined(message.cc), message.preview]
            var seen = Set<Int>()
            for (index, text) in fields.enumerated() {
                let field = foldTrimmed(text)
                lengths[index] = Double(SearchText.wordCount(field))
                totals[index] += lengths[index]
                let bytes = Array(field.utf8)
                counts[index] = needles.map { $0.count(in: bytes) }
                for (term, count) in counts[index].enumerated() where count > 0 { seen.insert(term) }
            }
            for term in seen { frequency[term] += 1 }
        }
        return Document(lengths: lengths, counts: counts, personal: personal, base: exact + role + 0.45 * semantic)
    }

    let total = Double(messages.count)
    let averages = totals.map { $0 > 0 ? $0 / total : 1 }
    let rarity = frequency.map { log1p((total - Double($0) + 0.5) / (Double($0) + 0.5)) }
    // Divide by the highest possible score so that a long query does not drown out the other signals.
    let sum = rarity.reduce(0, +)
    let ceiling = sum == 0 ? 1 : sum
    return documents.map { document in
        var lexical = 0.0
        for (term, rare) in rarity.enumerated() {
            var tf = 0.0
            for (index, field) in SearchFieldWeight.all.enumerated() {
                let norm = 1 + field.lengthNormalization * (document.lengths[index] / averages[index] - 1)
                tf += field.weight * Double(document.counts[index][term]) / norm
            }
            lexical += rare * tf / (SearchFieldWeight.saturation + tf)
        }
        return (document.base + lexical / ceiling) * (1 + document.personal)
    }
}

private func foldTrimmed(_ text: String) -> String { SearchText.trim(SearchText.fold(text)) }
private func joined(_ addresses: [EmailAddress]) -> String {
    addresses.map { "\($0.name ?? "") \($0.email)" }.joined(separator: " ")
}
