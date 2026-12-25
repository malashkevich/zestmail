import Foundation
import ZestCore

/// An operator in the search text: where it is and what it means.
public struct SearchOperator: Sendable, Hashable {
    public enum Meaning: Sendable, Hashable {
        case condition(SearchCondition)
        /// A folder or label by its name; the app knows which one that is, see `SearchContainer.find`.
        case container(String, isNegated: Bool)
        /// "from:" so far, or a value that means nothing: "before:soon". Such an operator changes nothing.
        case unfinished
    }

    /// The operator, without the minus in front: "from", "older_than".
    public var name: String
    /// Without quotes.
    public var value: String
    public var meaning: Meaning
    /// Place in the text the query was made from.
    public var range: Range<String.Index>
}

/// Reads the operators out of the text.
///
/// An operator is a known name, a colon and a value without a space in between: `from:ann`, `subject:"spring invoice"`,
/// `subject:(spring invoice)`. Several values are separated by commas, any of them fits: `from:ann,bob`. A minus in front
/// means "not"; it works before a word and a phrase too. Anything else with a colon is ordinary text.
struct OperatorReader {
    let input: String
    /// The address behind "me" in `to:me`.
    var me: String?
    var now = Date()
    var calendar = Calendar.current

    private(set) var operators: [SearchOperator] = []
    /// The text without them.
    private(set) var rest = ""

    init(_ input: String, me: String?, now: Date, calendar: Calendar) {
        self.input = input; self.me = me; self.now = now; self.calendar = calendar
        read()
    }

    static let names = ["from", "to", "cc", "with", "subject", "has", "is", "before", "after", "since", "on",
                        "older_than", "newer_than", "older", "newer", "in", "label", "folder", "filename"]

    private static func isQuote(_ character: Character) -> Bool { "\"\u{201C}\u{201D}".contains(character) }
    private static func isSpace(_ character: Character) -> Bool { character.unicodeScalars.allSatisfy(SearchText.isWhitespace) }

    private mutating func read() {
        var pieces: [Substring] = []
        var index = input.startIndex
        while index < input.endIndex {
            if Self.isSpace(input[index]) { input.formIndex(after: &index); continue }
            let start = index
            let isNegated = input[index] == "-"
            if isNegated { input.formIndex(after: &index) }
            if let (name, valueStart) = operatorName(at: index) {
                let (values, end) = values(from: valueStart)
                let value = values.joined(separator: ",")
                operators.append(SearchOperator(name: name, value: value, meaning: meaning(name, values, isNegated), range: start..<end))
                index = end
                continue
            }
            let end = pieceEnd(from: index)
            let piece = input[index..<end]
            // "-" alone and "-->" exclude nothing.
            if isNegated, let first = piece.first(where: { !Self.isQuote($0) }), piece.count > 0, first.isLetter || first.isNumber {
                let words = SearchText.trim(piece.filter { !Self.isQuote($0) })
                operators.append(SearchOperator(name: "", value: words, meaning: .condition(SearchCondition(.text(words), isNegated: true)), range: start..<end))
            } else {
                pieces.append(input[start..<end])
            }
            index = end
        }
        rest = operators.isEmpty ? SearchText.trim(input) : pieces.joined(separator: " ")
    }

    private func operatorName(at start: String.Index) -> (String, String.Index)? {
        var end = start
        while end < input.endIndex, input[end].isASCII, input[end].isLetter || input[end] == "_" { input.formIndex(after: &end) }
        guard end < input.endIndex, input[end] == ":" else { return nil }
        let name = input[start..<end].lowercased()
        return Self.names.contains(name) ? (name, input.index(after: end)) : nil
    }

    /// A word, or a phrase up to the closing quote. An unclosed quote is part of the word, as in `SearchQuery.phrases`.
    private func pieceEnd(from start: String.Index) -> String.Index {
        if start < input.endIndex, Self.isQuote(input[start]),
           let close = input[input.index(after: start)...].firstIndex(where: Self.isQuote) {
            return input.index(after: close)
        }
        return input[start...].dropFirst().firstIndex { Self.isSpace($0) || Self.isQuote($0) } ?? input.endIndex
    }

    private func values(from start: String.Index) -> ([String], String.Index) {
        var values: [String] = [], current = "", index = start
        var closing: ((Character) -> Bool)?
        while index < input.endIndex {
            let character = input[index]
            if let isEnd = closing {
                if isEnd(character) { closing = nil } else { current.append(character) }
            } else if Self.isQuote(character) {
                closing = Self.isQuote
            } else if character == "(", current.isEmpty {
                closing = { $0 == ")" }
            } else if Self.isSpace(character) {
                break
            } else if character == "," {
                values.append(current)
                current = ""
            } else {
                current.append(character)
            }
            input.formIndex(after: &index)
        }
        values.append(current)
        return (values.map { SearchText.trim($0) }.filter { !$0.isEmpty }, index)
    }

    // MARK: - Meaning

    private func meaning(_ name: String, _ values: [String], _ isNegated: Bool) -> SearchOperator.Meaning {
        guard let value = values.first else { return .unfinished }
        func condition(_ test: SearchCondition.Test, _ negated: Bool = false) -> SearchOperator.Meaning {
            .condition(SearchCondition(test, isNegated: negated != isNegated))
        }
        let word = value.lowercased(), whole = values.joined(separator: " ")
        switch name {
        case "from", "to", "cc", "with":
            let people = values.map { $0.lowercased() == "me" ? me ?? $0 : $0 }.filter { !SearchText.tokens($0).isEmpty }
            guard !people.isEmpty, let role = ParticipantRole(rawValue: name) else { return .unfinished }
            return condition(.person(people, role))
        case "subject": return SearchText.tokens(whole).isEmpty ? .unfinished : condition(.subject(whole))
        case "filename": return SearchText.tokens(value).isEmpty ? .unfinished : condition(.filename(value))
        case "has":
            return switch word {
            case "attachment", "attachments": condition(.hasAttachment)
            case "invitation", "invitations", "invite": condition(.local(.invitation))
            default: .unfinished
            }
        case "is":
            return switch word {
            case "unread": condition(.isUnread)
            case "read": condition(.isUnread, true)
            case "starred", "flagged": condition(.isFlagged)
            case "unstarred", "unflagged": condition(.isFlagged, true)
            case "vip": condition(.local(.vip))
            case "newsletter", "newsletters", "list": condition(.local(.mailingList))
            default: .unfinished
            }
        case "in", "label", "folder": return .container(value, isNegated: isNegated)
        default:
            let dates = SearchDates(now: now, calendar: calendar)
            guard let period = dates.period(word) else { return .unfinished }
            switch name {
            case "before", "older_than", "older": return condition(.date(from: nil, until: period.start))
            case "after", "since", "newer_than", "newer": return condition(.date(from: period.start, until: nil))
            default: return condition(.date(from: period.start, until: period.end))
            }
        }
    }
}

/// Dates as people write them in a search. Everything is a period: a day, a month or a year.
struct SearchDates {
    var now: Date
    var calendar: Calendar

    /// "2026-03-14", "2026/3/14", "2026-03", "2026", "14.03.2026", "3/14/2026", "today", "yesterday", "monday", "march",
    /// and "7d", "2w", "3m", "1y": the day that long ago.
    func period(_ text: String) -> DateInterval? {
        switch text {
        case "today": return day(offset: 0)
        case "yesterday": return day(offset: -1)
        default: break
        }
        if let ago = ago(text) { return ago }
        if let named = named(text) { return named }

        let separators = text.filter { !$0.isNumber }
        guard Set(separators).count <= 1, separators.allSatisfy({ "-/.".contains($0) }) else { return nil }
        let pieces = text.split(omittingEmptySubsequences: false) { !$0.isNumber }
        let numbers = pieces.compactMap { Int($0) }
        guard numbers.count == pieces.count else { return nil }
        if pieces[0].count == 4 {
            return date(numbers[0], numbers.count > 1 ? numbers[1] : nil, numbers.count > 2 ? numbers[2] : nil, count: numbers.count)
        }
        guard numbers.count == 3, pieces[2].count == 4 else { return nil }
        // Dots mean the day comes first everywhere. With slashes the order depends on the country, unless one of the
        // numbers cannot be a month.
        let isDayFirst = numbers[0] > 12 || (numbers[1] <= 12 && (separators.first == "." || !isMonthFirst))
        return date(numbers[2], numbers[isDayFirst ? 1 : 0], numbers[isDayFirst ? 0 : 1], count: 3)
    }

    private var isMonthFirst: Bool {
        let format = DateFormatter.dateFormat(fromTemplate: "Md", options: 0, locale: calendar.locale ?? .current) ?? "M/d"
        guard let month = format.firstIndex(of: "M"), let day = format.firstIndex(of: "d") else { return true }
        return month < day
    }

    private func day(offset: Int) -> DateInterval? {
        calendar.date(byAdding: .day, value: offset, to: now).flatMap { calendar.dateInterval(of: .day, for: $0) }
    }

    private func date(_ year: Int, _ month: Int?, _ day: Int?, count: Int) -> DateInterval? {
        guard count <= 3, (1970...2200).contains(year) else { return nil }
        let parts = DateComponents(year: year, month: month ?? 1, day: day ?? 1)
        guard let date = calendar.date(from: parts) else { return nil }
        // The calendar accepts February 30 and turns it into March.
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == year, back.month == parts.month, back.day == parts.day else { return nil }
        return calendar.dateInterval(of: count == 1 ? .year : count == 2 ? .month : .day, for: date)
    }

    private func ago(_ text: String) -> DateInterval? {
        guard let last = text.last, let count = Int(text.dropLast()), (0...10_000).contains(count) else { return nil }
        let unit: (Calendar.Component, Int)? = switch last {
        case "d": (.day, 1)
        case "w": (.day, 7)
        case "m": (.month, 1)
        case "y": (.year, 1)
        default: nil
        }
        guard let unit, let date = calendar.date(byAdding: unit.0, value: -count * unit.1, to: now) else { return nil }
        return calendar.dateInterval(of: .day, for: date)
    }

    /// The last such day or month: "monday" is today or in the past week. English names, from three letters on.
    private func named(_ text: String) -> DateInterval? {
        guard text.count >= 3 else { return nil }
        let days = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
        let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        let today = calendar.dateComponents([.weekday, .month, .year], from: now)
        if let index = days.firstIndex(where: { $0.hasPrefix(text) }), let weekday = today.weekday {
            return day(offset: -((weekday - 1 - index + 7) % 7))
        }
        if let index = months.firstIndex(where: { $0.hasPrefix(text) }), let month = today.month, let year = today.year {
            return date(index + 1 <= month ? year : year - 1, index + 1, nil, count: 2)
        }
        return nil
    }
}

/// A folder or label for `in:` and for the suggestions.
public struct SearchContainer<ID: Hashable & Sendable>: Sendable, Hashable {
    public var id: ID
    /// "Projects", as the sidebar shows it.
    public var title: String
    /// With the parents: "Work/Projects".
    public var path: String
    public var role: MailboxRole?
    public init(id: ID, title: String, path: String, role: MailboxRole? = nil) {
        self.id = id; self.title = title; self.path = path; self.role = role
    }

    /// What to write after `in:`.
    public var operatorValue: String {
        let name = role.map { $0 == .flagged ? "starred" : $0 == .junk ? "spam" : $0.rawValue } ?? path
        return name.contains(where: { $0.isWhitespace || ",()".contains($0) }) ? "\"\(name)\"" : name
    }

    private static var roleNames: [String: MailboxRole] {
        ["inbox": .inbox, "sent": .sent, "drafts": .drafts, "draft": .drafts, "archive": .archive, "trash": .trash, "bin": .trash, "deleted": .trash,
         "spam": .junk, "junk": .junk, "starred": .flagged, "flagged": .flagged, "all": .all, "anywhere": .all]
    }

    /// The container behind a name: a full match first, then the only one that begins so. Case, spaces, hyphens and
    /// slashes make no difference: "work-projects" is "Work/Projects".
    public static func find(_ name: String, in containers: [Self]) -> Self? {
        func key(_ text: String) -> String { SearchText.tokens(text).joined(separator: " ") }
        let wanted = key(name)
        guard !wanted.isEmpty else { return nil }
        if let role = roleNames[wanted], let found = containers.first(where: { $0.role == role }) { return found }
        if let found = containers.first(where: { key($0.path) == wanted }) ?? containers.first(where: { key($0.title) == wanted }) { return found }
        let similar = containers.filter { key($0.path).hasPrefix(wanted) || key($0.title).hasPrefix(wanted) }
        // A parent and its children begin the same.
        let top = similar.filter { item in !similar.contains { $0 != item && key(item.path).hasPrefix(key($0.path) + " ") } }
        return top.count == 1 ? top[0] : nil
    }
}
