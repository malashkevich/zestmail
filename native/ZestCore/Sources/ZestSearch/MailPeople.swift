import Foundation
import ZestCore

/// A contact from the address book.
public struct SavedContact: Sendable, Hashable {
    public var name: String
    public var emails: [String]
    /// The mail service has collected the address by itself: worth suggesting, but nobody the user has chosen to keep.
    public var isCollected: Bool
    public init(name: String, emails: [String], isCollected: Bool = false) {
        self.name = name; self.emails = emails; self.isCollected = isCollected
    }
}

/// A person from the contacts and correspondence of one account: suggestions, recognizing a name in the query,
/// ranking.
public struct MailPerson: Sendable, Hashable {
    public var name: String?
    /// The address in the spelling in which it was first seen.
    public var email: String
    /// The address in lowercase.
    public let key: String
    public let isSelf: Bool
    public let isSaved: Bool
    /// Messages from them.
    public internal(set) var received = 0
    /// Messages to them personally (not in copy).
    public internal(set) var sent = 0
    public internal(set) var lastSent: Date?
    public internal(set) var lastSeen: Date?
    /// The whole folded name.
    public internal(set) var fullName = ""
    /// The beginnings by which the person is found: parts of the name and the address.
    var words: [String] = []
    /// Parts of the name in Latin script. Empty if there is an address in place of the name.
    var nameParts: [String] = []

    public var address: EmailAddress { EmailAddress(name: name, email: email) }
}

/// The account's people. Contacts come first, then message participants in order of appearance.
public func buildMailPeople(contacts: [SavedContact] = [], messages: some Sequence<SearchableMessage> = [],
                            owner: String) -> [MailPerson] {
    var people: [MailPerson] = []
    var positions: [String: Int] = [:]
    let own = SearchText.addressKey(owner)

    func add(_ address: String, name: String?, saved: Bool = false) -> Int? {
        let email = SearchText.trim(address)
        let key = SearchText.lowercase(email)
        let position: Int
        if let known = positions[key] {
            position = known
        } else {
            guard EmailSyntax.isEmail(email) else { return nil }
            position = people.count
            positions[key] = position
            people.append(MailPerson(email: email, key: key, isSelf: key == own, isSaved: saved))
        }
        if people[position].name == nil, let name {
            let trimmed = SearchText.trim(name)
            if !trimmed.isEmpty { people[position].name = trimmed }
        }
        return position
    }

    // The saved ones first: their names win, and an address in both lists counts as saved.
    for contact in contacts.filter({ !$0.isCollected }) + contacts.filter(\.isCollected) {
        for email in contact.emails { _ = add(email, name: contact.name, saved: !contact.isCollected) }
    }
    for message in messages {
        var isOwn = false
        for author in message.from {
            guard let sender = add(author.email, name: author.name) else { continue }
            if people[sender].isSelf { isOwn = true; continue }
            people[sender].received += 1
            people[sender].lastSeen = latest(people[sender].lastSeen, message.date)
        }
        for copy in message.cc { _ = add(copy.email, name: copy.name) }
        for recipient in message.to {
            // The other recipients of an incoming message get into suggestions, but we did not write to them.
            guard let person = add(recipient.email, name: recipient.name), isOwn, !people[person].isSelf else { continue }
            people[person].sent += 1
            people[person].lastSent = latest(people[person].lastSent, message.date)
            people[person].lastSeen = latest(people[person].lastSeen, message.date)
        }
    }

    indexNames(&people)
    return people
}

/// The same from a ready summary of the correspondence (the database computes it).
public func buildMailPeople(contacts: [SavedContact] = [], correspondents: [Correspondent], owner: String) -> [MailPerson] {
    var people = buildMailPeople(contacts: contacts, owner: owner)
    var positions = Dictionary(uniqueKeysWithValues: people.enumerated().map { ($0.element.key, $0.offset) })
    let own = SearchText.addressKey(owner)
    for item in correspondents {
        let email = SearchText.trim(item.address.email), key = SearchText.lowercase(email)
        let position: Int
        if let known = positions[key] {
            position = known
        } else {
            guard EmailSyntax.isEmail(email) else { continue }
            position = people.count
            positions[key] = position
            people.append(MailPerson(email: email, key: key, isSelf: key == own, isSaved: false))
        }
        if people[position].name == nil, let name = item.address.name.map(SearchText.trim), !name.isEmpty {
            people[position].name = name
        }
        people[position].received = item.received
        people[position].sent = item.sent
        people[position].lastSent = item.lastSent
        people[position].lastSeen = item.lastSeen
    }
    indexNames(&people)
    return people
}

private func indexNames(_ people: inout [MailPerson]) {
    for index in people.indices {
        let fullName = NameFolding.fold(people[index].name ?? "")
        let nameWords = SearchText.words(fullName)
        people[index].fullName = fullName
        if !fullName.utf8.contains(UInt8(ascii: "@")) { people[index].nameParts = nameWords.map(NameFolding.romanize) }
        var seen = Set<String>()
        people[index].words = (fullName.splitOnSpaces() + nameWords + SearchText.words(people[index].key))
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

private func latest(_ known: Date?, _ date: Date) -> Date { known.map { max($0, date) } ?? date }

/// Up to three suggestions. First an exact address, then an exact name, then word beginnings; correspondence
/// breaks ties.
public func suggestMailPeople(_ people: [MailPerson], query: String) -> [EmailAddress] {
    let raw = SearchText.lowercase(SearchText.trim(query))
    let text = NameFolding.fold(raw)
    guard !raw.isEmpty, !text.isEmpty else { return [] }
    let terms = text.splitOnSpaces()
    var best: [(person: MailPerson, score: Int)] = []

    func offer(_ person: MailPerson, _ score: Int) {
        let position = best.firstIndex { row in
            score > row.score || (score == row.score && hasCloserHistory(person, than: row.person))
        }
        if position == nil, best.count == 3 { return }
        best.insert((person, score), at: position ?? best.count)
        if best.count > 3 { best.removeLast() }
    }

    let isAddress = raw.utf8.contains(UInt8(ascii: "@"))
    for person in people {
        if person.key == raw {
            offer(person, 3)
        } else if person.isSelf {
            continue
        } else if isAddress {
            if person.key.hasScalarPrefix(raw) { offer(person, 1) }
        } else if person.fullName == text {
            offer(person, 2)
        } else if terms.allSatisfy({ term in
            person.key.hasScalarPrefix(term) || person.words.contains { $0.hasScalarPrefix(term) }
        }) {
            offer(person, 1)
        }
    }

    // Transliteration and typos only when nobody matched literally, and never for an address.
    if best.isEmpty, text.utf16.count >= 3, text.unicodeScalars.allSatisfy(NameFolding.isPlainNameScalar) {
        let parts = terms.map(NameFolding.romanize)
        let typo = parts.count == 1 && parts[0].utf16.count >= 4 ? Array(parts[0].utf16) : nil
        for person in people where !person.isSelf {
            if parts.allSatisfy({ term in !term.isEmpty && person.nameParts.contains { $0.hasScalarPrefix(term) } }) {
                offer(person, 1)
            } else if let typo, person.nameParts.contains(where: { NameFolding.isOneEdit(typo, $0) }) {
                offer(person, 0)
            }
        }
    }
    return best.map(\.person.address)
}

/// A suggestion in the search field: a person and the query words that don't refer to them.
public struct PersonSuggestion: Sendable, Hashable, Identifiable {
    public var person: EmailAddress
    /// Stays in the search field when the person is chosen.
    public var rest: String
    public init(person: EmailAddress, rest: String = "") { self.person = person; self.rest = rest }
    public var id: String { SearchText.addressKey(person.email) }
}

/// Suggestions for the search field: `suggestMailPeople` over the whole text, and if nobody is found that way,
/// a person at the start or the end of the query ("анна договор"). In the second case the name must be written
/// in full: otherwise almost any word would start somebody's last name.
public func suggestSearchPeople(_ people: [MailPerson], query: String) -> [PersonSuggestion] {
    let whole = suggestMailPeople(people, query: query)
    let tokens = query.unicodeScalars.split(whereSeparator: SearchText.isWhitespace).map { String($0) }
    guard whole.isEmpty, tokens.count > 1, tokens.count <= 8 else { return whole.map { PersonSuggestion(person: $0) } }
    for count in stride(from: tokens.count - 1, to: 0, by: -1) {
        for (name, rest) in [(tokens.prefix(count), tokens.dropFirst(count)), (tokens.suffix(count), tokens.dropLast(count))] {
            let found = peopleNamed(name.map(NameFolding.fold), in: people)
            if !found.isEmpty { return found.map { PersonSuggestion(person: $0, rest: rest.joined(separator: " ")) } }
        }
    }
    return []
}

/// Up to three people for whom every word is present whole in the name or equals the address.
private func peopleNamed(_ words: [String], in people: [MailPerson]) -> [EmailAddress] {
    guard words.allSatisfy({ $0.utf16.count >= 3 }) else { return [] }
    let latin = words.map(NameFolding.romanize)
    let isName = words.allSatisfy { $0.unicodeScalars.allSatisfy(NameFolding.isPlainNameScalar) }
    var best: [MailPerson] = []
    for person in people where !person.isSelf {
        let isMatch = words.count == 1 && person.key == words[0]
            || isName && latin.allSatisfy(person.nameParts.contains)
        guard isMatch else { continue }
        let position = best.firstIndex { hasCloserHistory(person, than: $0) } ?? best.count
        if position < 3 { best.insert(person, at: position) }
        if best.count > 3 { best.removeLast() }
    }
    return best.map(\.address)
}

/// Mutual correspondence, then contacts and those written to often, recent outgoing, frequency. The volume of incoming mail is capped: a
/// newsletter must not push people out.
private func hasCloserHistory(_ a: MailPerson, than b: MailPerson) -> Bool {
    let mutualA = a.sent > 0 && a.received > 0, mutualB = b.sent > 0 && b.received > 0
    if mutualA != mutualB { return mutualA }
    let familiarA = a.isSaved || a.sent >= 3, familiarB = b.isSaved || b.sent >= 3
    if familiarA != familiarB { return familiarA }
    if a.lastSent != b.lastSent { return (a.lastSent ?? .distantPast) > (b.lastSent ?? .distantPast) }
    if a.isSaved != b.isSaved { return a.isSaved }
    if a.sent != b.sent { return a.sent > b.sent }
    let receivedA = min(a.received, 3), receivedB = min(b.received, 3)
    if receivedA != receivedB { return receivedA > receivedB }
    if a.lastSeen != b.lastSeen { return (a.lastSeen ?? .distantPast) > (b.lastSeen ?? .distantPast) }
    return AddressOrder.precedes(a.key, b.key)
}

/// Name folding and a common spelling for Cyrillic and Latin.
enum NameFolding {
    /// Like `SearchText.fold`, but any run of whitespace is one space.
    static func fold(_ value: String) -> String {
        let folded = SearchText.fold(value)
        guard folded.unicodeScalars.contains(where: SearchText.isWhitespace) else { return folded }
        var result = String.UnicodeScalarView()
        var inSpace = false
        for scalar in folded.unicodeScalars {
            if SearchText.isWhitespace(scalar) {
                if !inSpace { result.append(" ") }
                inSpace = true
            } else {
                result.append(scalar)
                inSpace = false
            }
        }
        return String(result)
    }

    /// An approximate Latin spelling: "Виктор", "Victor" and "Viktor" are the same.
    static func romanize(_ value: String) -> String {
        var source: [Unicode.Scalar] = []
        for scalar in value.unicodeScalars {
            if isCyrillic(scalar) { source.append(contentsOf: (latin[scalar] ?? "").unicodeScalars) } else { source.append(scalar) }
        }
        var result = String.UnicodeScalarView()
        for (index, scalar) in source.enumerated() {
            switch scalar {
            case "c":
                let next = index + 1 < source.count ? source[index + 1] : nil
                switch next {
                case "e", "i", "y": result.append("s")
                case "a", "o", "u", "k", "t", "r", "l": result.append("k")
                default: result.append("c")
                }
            case "x": result.append("k"); result.append("s")
            default: result.append(scalar)
            }
        }
        // Алексей and Alexey: a final ey or ej is the same as ei.
        if let last = result.last, last == "y" || last == "j", result.dropLast().last == "e" {
            result.removeLast()
            result.append("i")
        }
        return String(result)
    }

    /// One substitution, insertion, missing letter or swap of neighbours.
    static func isOneEdit(_ a: [UInt16], _ word: String) -> Bool {
        guard abs(a.count - word.utf16.count) <= 1 else { return false }
        let b = Array(word.utf16)
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        if a.count > b.count { return a[(i + 1)...] == b[i...] }
        if a.count < b.count { return a[i...] == b[(i + 1)...] }
        guard i < a.count else { return true }
        if a[(i + 1)...] == b[(i + 1)...] { return true }
        return i + 1 < a.count && a[i] == b[i + 1] && a[i + 1] == b[i] && a[(i + 2)...] == b[(i + 2)...]
    }

    /// `[а-я]`: by now the letters ё and й are already folded to е and и.
    static func isCyrillic(_ scalar: Unicode.Scalar) -> Bool { ("а"..."я").contains(scalar) }
    static func isPlainNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || ("a"..."z").contains(scalar) || isCyrillic(scalar)
    }

    private static let latin: [Unicode.Scalar: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ж": "zh", "з": "z", "и": "i", "к": "k", "л": "l",
        "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f", "х": "kh", "ц": "ts",
        "ч": "ch", "ш": "sh", "щ": "shch", "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
    ]
}

extension String {
    /// JavaScript's `split(' ')`: empty parts are kept.
    func splitOnSpaces() -> [String] {
        unicodeScalars.split(separator: " ", omittingEmptySubsequences: false).map { String($0) }
    }
}
