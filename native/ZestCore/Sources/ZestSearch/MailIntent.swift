import Foundation
import ZestCore

/// A person recognized at the start of the query, and the rest, which is searched as text.
public struct MailIntent: Sendable, Hashable {
    public var person: EmailAddress
    public var rest: String
    public init(person: EmailAddress, rest: String) { self.person = person; self.rest = rest }
}

/// Turns the start of the query into an address filter only if the name is given in full and unambiguously.
/// Word beginnings, typos and several addresses of one person are left to the suggestions.
public func detectMailIntent(_ people: [MailPerson], query: String) -> MailIntent? {
    let tokens = query.unicodeScalars.split(whereSeparator: SearchText.isWhitespace).map { String($0) }
    guard let first = tokens.first else { return nil }
    func intent(_ person: EmailAddress, dropping count: Int) -> MailIntent {
        MailIntent(person: person, rest: tokens.dropFirst(count).joined(separator: " "))
    }

    if first.utf8.contains(UInt8(ascii: "@")) {
        guard first.utf16.count <= 320, EmailSyntax.isEmail(first), hasLetterDomain(first),
              !first.unicodeScalars.contains(where: { "\"',;:".unicodeScalars.contains($0) }) else { return nil }
        let key = SearchText.lowercase(first)
        return intent(people.first { $0.key == key }?.address ?? EmailAddress(email: first), dropping: 1)
    }

    let words = tokens.map(NameFolding.fold)
    let given = words[0]
    guard tokens.count >= 2, !genericNames.contains(given), isGivenName(given) else { return nil }
    let phonetic = words.map(NameFolding.romanize)
    let isCyrillic = given.unicodeScalars.contains(where: NameFolding.isCyrillic)

    // Silent endings between alphabets: Sarah → Сара, Spence → Спенс.
    func soundsLike(_ part: String, _ index: Int) -> Bool {
        guard index < phonetic.count, phonetic[index].utf16.count >= 2 else { return false }
        let (latin, transliterated) = isCyrillic ? (part, phonetic[index]) : (phonetic[index], part)
        return latin == transliterated || droppingSilentEnding(latin) == transliterated
    }

    var full: MailPerson?
    var single: MailPerson?
    var isAmbiguous = false
    var length = 0
    for person in people where !person.isSelf && !person.nameParts.isEmpty {
        let isLiteral = person.fullName == given || person.fullName.hasScalarPrefix(given + " ")
        let isCrossScript = isCyrillic != (person.fullName.unicodeScalars.first.map(NameFolding.isCyrillic) ?? false)
        guard isLiteral || (isCrossScript && soundsLike(person.nameParts[0], 0)) else { continue }
        if isLiteral {
            if single != nil { isAmbiguous = true }
            single = person
        }
        let parts = person.fullName.splitOnSpaces()
        let count = parts.count
        guard count >= 2, count <= words.count, count >= length else { continue }
        let isSame = parts.elementsEqual(words.prefix(count))
        guard isSame || (isCrossScript && count == person.nameParts.count
            && person.nameParts.enumerated().allSatisfy { soundsLike($0.element, $0.offset) }) else { continue }
        full = count == length ? nil : person
        length = count
    }

    // An ambiguous full name does not turn into a search by first name only.
    if length > 0 { return full.map { intent($0.address, dropping: length) } }
    guard let single, !isAmbiguous, given.utf16.count >= 3, single.isSaved || single.sent > 0 else { return nil }
    // The second word looks like an unfinished last name: wait until it is typed in full.
    let nameWords = single.fullName.splitOnSpaces()
    if nameWords.count > 1, nameWords[1].hasScalarPrefix(words[1]) { return nil }
    return intent(single.address, dropping: 1)
}

/// `/\.\p{L}{2,}$/u`
private func hasLetterDomain(_ address: String) -> Bool {
    let scalars = Array(address.unicodeScalars)
    let letters = scalars.reversed().prefix(while: SearchText.isLetter).count
    return letters >= 2 && letters < scalars.count && scalars[scalars.count - letters - 1] == "."
}

/// `/^\p{L}[\p{L}’'-]+$/u`
private func isGivenName(_ name: String) -> Bool {
    let scalars = name.unicodeScalars
    guard scalars.count >= 2, let first = scalars.first, SearchText.isLetter(first) else { return false }
    return scalars.dropFirst().allSatisfy { SearchText.isLetter($0) || $0 == "\u{2019}" || $0 == "'" || $0 == "-" }
}

/// `replace(/(?<=a)h$|(?<=s)e$/, '')`
private func droppingSilentEnding(_ name: String) -> String {
    name.hasSuffix("ah") || name.hasSuffix("se") ? String(name.dropLast()) : name
}

/// Shared mailboxes, topics and dates often stand where a name would be.
private let genericNames: Set<String> = [
    "account", "accounts", "admin", "alerts", "apple", "billing", "booking", "calendar", "client",
    "contract", "customer", "delivery", "design", "finance", "google", "help", "info", "invoice",
    "mail", "marketing", "meeting", "news", "order", "payment", "project", "receipt", "report",
    "sales", "security", "service", "support", "team", "update", "will", "may", "april", "june",
    "поддержка", "служба", "команда", "счет", "оплата", "договор", "проект", "встреча", "заказ",
]
