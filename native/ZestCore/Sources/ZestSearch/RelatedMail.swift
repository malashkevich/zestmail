import Foundation
import ZestCore

// "Related" messages: the results are supplemented with subjects close in meaning. There are no models and no
// network here, only a dictionary of concepts and the subject statistics of this very mailbox.

public struct RelatedMessage: Sendable, Hashable {
    public var id: RemoteMessageID
    /// From 0 to 1. Passed to `SearchRankingContext.semantic`.
    public var score: Double
}

/// Messages that don't contain the query words but are about the same thing. The order is as in `messages`.
public func relatedMail(_ messages: [SearchableMessage], terms: [String]) -> [RelatedMessage] {
    guard !terms.isEmpty, !terms.contains(where: { $0.contains("@") || $0.contains("\"") }) else { return [] }
    let tokens = conceptWords(terms.joined(separator: " "))
    let query = Concepts.axes(of: tokens)
    if query.isEmpty { return tokens.count == 1 ? contextMatches(messages, term: tokens[0]) : [] }
    // Names, numbers and unknown words must match literally.
    let modifiers = tokens.filter { Concepts.axis[$0] == nil }
    let required = MailMatcher(terms: modifiers)
    let exact = MailMatcher(terms: terms)

    return messages.compactMap { message in
        let subject = Concepts.axes(of: conceptWords(message.subject))
        let document = subject.union(Concepts.axes(of: conceptWords(message.preview)))
        guard query.isSubset(of: document) else { return nil }
        let header = FoldedHeader(message)
        guard !exact.matches(header), modifiers.isEmpty || required.matches(header) else { return nil }
        // Extra words in a reply must not dilute a fitting thread subject.
        let isInSubject = query.isSubset(of: subject)
        let cosine = (Double(query.count) / Double(isInSubject ? subject.count : document.count)).squareRoot()
        guard isInSubject || cosine >= 0.45 else { return nil }
        return RelatedMessage(id: message.id, score: isInSubject ? cosine : cosine * 0.8)
    }
}

/// For a word outside the dictionary: the subjects where it occurs give a context, and similar subjects are
/// found by it (Rocchio feedback). Identical reply subjects count as one piece of evidence.
private func contextMatches(_ messages: [SearchableMessage], term: String) -> [RelatedMessage] {
    let letters = term.unicodeScalars
    guard letters.count >= 5, letters.allSatisfy(SearchText.isLetter), messages.count >= 6 else { return [] }
    var documents: [String: Set<String>] = [:]
    var frequency: [String: Int] = [:]
    var support: [String: Int] = [:]
    var positives = 0
    let subjects = messages.map { withoutReplyPrefix($0.subject) }
    for subject in subjects where documents[subject] == nil {
        let words = Set(conceptWords(subject).filter { $0.utf16.count >= 4 && !contextStopWords.contains($0) })
        documents[subject] = words
        let isPositive = words.contains(term)
        if isPositive { positives += 1 }
        for word in words {
            frequency[word, default: 0] += 1
            if isPositive, word != term { support[word, default: 0] += 1 }
        }
    }
    let total = Double(documents.count)
    guard positives >= 3, Double(positives) <= total / 2 else { return [] }
    func rarity(_ word: String) -> Double { log((1 + total) / (1 + Double(frequency[word] ?? 0))) }

    var centroid: [String: Double] = [:]
    var norm = 0.0
    // The word order is fixed so that the sum does not depend on hashing.
    for (word, count) in support.sorted(by: { $0.key < $1.key }) {
        guard Double(count) >= max(2, Double(positives) / 2), Double(frequency[word] ?? 0) <= total * 0.75 else { continue }
        let weight = Double(count) * rarity(word)
        centroid[word] = weight
        norm += weight * weight
    }
    guard centroid.count >= 2 else { return [] }

    let exact = MailMatcher(terms: [term])
    return zip(messages, subjects).compactMap { message, subject in
        var dot = 0.0, length = 0.0, overlap = 0
        for word in (documents[subject] ?? []).sorted() {
            let weight = rarity(word)
            length += weight * weight
            guard let shared = centroid[word] else { continue }
            overlap += 1
            dot += weight * shared
        }
        let similarity = dot / (norm * length).squareRoot()
        guard overlap >= 2, similarity >= 0.6, !exact.matches(message) else { return nil }
        return RelatedMessage(id: message.id, score: 0.7 * similarity)
    }
}

private let contextStopWords: Set<String> = [
    "from", "your", "with", "this", "about", "того", "ваша", "ваше", "ваши", "этого",
]

/// Lowercase and ё → е; other diacritics stay, unlike in word search.
private func conceptWords(_ text: String) -> [String] {
    SearchText.words(String(String.UnicodeScalarView(SearchText.lowercase(text).unicodeScalars.map { $0 == "ё" ? "е" : $0 })))
}

/// `replace(/^(?:(?:re|fw|fwd):\s*)+/i, '')` on a lowercase subject.
private func withoutReplyPrefix(_ subject: String) -> String {
    var rest = SearchText.lowercase(subject).unicodeScalars[...]
    while let prefix = ["re:", "fw:", "fwd:"].first(where: { rest.starts(with: $0.unicodeScalars) }) {
        rest = rest.dropFirst(prefix.unicodeScalars.count).drop(while: SearchText.isWhitespace)
    }
    return String(rest)
}

/// A bilingual dictionary: the words of one line are one concept.
private enum Concepts {
    static func axes(of words: [String]) -> Set<Int> { Set(words.compactMap { axis[$0] }) }

    static let axis: [String: Int] = Dictionary(
        groups.enumerated().flatMap { index, group in group.split(separator: " ").map { (String($0), index) } },
        uniquingKeysWith: { $1 })

    private static let groups = [
        "invoice invoices invoicing billing bill bills receipt receipts payment payments paid payable счет счета оплатить оплата оплате платеж платежи квитанция чек",
        "refund refunded refunds reimbursement reimburse cashback возврат возмещение компенсация",
        "meeting meetings appointment appointments conference call zoom meet sync созвон звонок встреча встречи встречу совещание",
        "schedule scheduling calendar invite invitation reschedule календарь приглашение расписание перенести",
        "contract contracts agreement agreements nda addendum договор договора контракт соглашение",
        "signature sign signed signing docusign autograph подпись подписать подписан",
        "delivery shipment shipped shipping tracking parcel dispatch доставка доставке отправление посылка трек",
        "flight flights boarding airfare airline авиабилет рейс перелет посадка",
        "hotel accommodation lodging отель гостиница проживание",
        "booking reservation reservations booked бронь бронирование",
        "deadline deadlines overdue due срок сроки дедлайн",
        "estimate estimates quote quotation pricing cost price стоимость цена смета оценка",
        "hiring recruitment recruiting candidate interview vacancy найм вакансия кандидат собеседование",
        "resume cv résumé резюме",
        "password passcode otp verification пароль подтверждение верификация",
        "subscription subscriptions renewal renew unsubscribe подписка продление отписаться",
        "presentation slides deck презентация слайды",
        "requirements specification specifications scope требования задание объем рамки",
        "budget funding financing бюджет финансирование",
        "discussion discussions conversation conversations обсуждение переписка",
        "project projects проект проекта проекты",
        "holiday holidays vacation leave отпуск каникулы",
        "support help assistance поддержка помощь",
        "purchase purchases order orders покупка заказ заказы",
    ]
}
