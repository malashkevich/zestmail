import Foundation
import ZestCore

/// A way to finish the operator at the end of the search text.
public struct SearchCompletion: Sendable, Hashable, Identifiable {
    /// What appears in the text: "is:unread".
    public var insertion: String
    /// In words: "Unread messages".
    public var detail: String
    /// The whole text after the choice.
    public var text: String
    public var id: String { insertion }
    /// The value is still to be typed.
    public var isOpen: Bool { insertion.hasSuffix(":") }
}

/// Operators and their values for the word being typed, which is the last one.
///
/// A bare name is offered from two letters on: "fr" → "from:". Values are offered right after the colon.
/// - Parameter people: for `from:` and the like. Whoever writes there the most comes first.
/// - Parameter containers: what to write after `in:`, and the title.
public func completeSearch(_ input: String, people: [MailPerson] = [], containers: [(value: String, title: String)] = [], limit: Int = 6) -> [SearchCompletion] {
    guard let last = input.last, !last.unicodeScalars.allSatisfy(SearchText.isWhitespace) else { return [] }
    // A phrase in quotes is not a place for an operator, but the value of one can be in quotes.
    let reader = OperatorReader(input, me: nil, now: Date(), calendar: .current)
    let word: Substring
    if let final = reader.operators.last, final.range.upperBound == input.endIndex, !final.name.isEmpty {
        word = input[final.range]
    } else {
        guard input.count(where: { "\"\u{201C}\u{201D}".contains($0) }) % 2 == 0 else { return [] }
        let start = input.lastIndex { $0.unicodeScalars.allSatisfy(SearchText.isWhitespace) }.map(input.index(after:)) ?? input.startIndex
        word = input[start...]
    }
    let before = input[..<word.startIndex], minus = word.hasPrefix("-") ? "-" : ""
    func completion(_ insertion: String, _ detail: String) -> SearchCompletion {
        SearchCompletion(insertion: minus + insertion, detail: detail, text: before + minus + insertion + (insertion.hasSuffix(":") ? "" : " "))
    }
    let typed = word.dropFirst(minus.count).lowercased()

    guard let colon = typed.firstIndex(of: ":") else {
        guard typed.count >= 2 else { return [] }
        return operatorHelp.filter { $0.name.hasPrefix(typed) }.prefix(limit).map { completion($0.name + ":", $0.detail) }
    }
    let name = String(typed[..<colon])
    let value = typed[typed.index(after: colon)...].filter { !"\"\u{201C}\u{201D}(".contains($0) }
    func offer(_ values: [(String, String)]) -> [SearchCompletion] {
        let fitting = values.filter { $0.0.filter { $0 != "\"" }.lowercased().hasPrefix(value) }
        // Nothing is left to finish.
        if fitting.count == 1, fitting[0].0.lowercased() == value { return [] }
        return fitting.prefix(limit).map { completion("\(name):\($0.0)", $0.1) }
    }
    switch name {
    case "is": return offer([("unread", "Unread messages"), ("read", "Read messages"), ("starred", "Starred messages"),
                              ("vip", "From your VIPs"), ("newsletter", "Newsletters and mailing lists")])
    case "has": return offer([("attachment", "Messages with attachments"), ("invitation", "Messages with an invitation")])
    case "before": return offer([("today", "Before today"), ("yesterday", "Before yesterday"), ("7d", "More than a week ago"), ("1m", "More than a month ago")])
    case "after", "since": return offer([("today", "Today"), ("yesterday", "Since yesterday"), ("7d", "In the last week"), ("1m", "In the last month")])
    case "on": return offer([("today", "Today"), ("yesterday", "Yesterday")])
    case "older_than", "older": return offer([("7d", "More than a week ago"), ("1m", "More than a month ago"), ("1y", "More than a year ago")])
    case "newer_than", "newer": return offer([("7d", "In the last week"), ("1m", "In the last month"), ("1y", "In the last year")])
    case "filename": return offer([("pdf", "PDF documents"), ("docx", "Word documents"), ("xlsx", "Excel sheets"), ("zip", "Archives")])
    case "in", "label", "folder":
        let wanted = SearchText.tokens(value).joined(separator: " ")
        return containers.filter { container in
            wanted.isEmpty || [container.value, container.title].contains { SearchText.tokens($0).joined(separator: " ").hasPrefix(wanted) }
                || container.value.split(separator: "/").contains { SearchText.tokens($0).joined(separator: " ").hasPrefix(wanted) }
        }.filter { $0.value.lowercased() != value }.prefix(limit).map { completion("\(name):\($0.value)", $0.title) }
    case "from", "to", "cc", "with":
        // Only the last of several values is being typed.
        let part = value.split(separator: ",", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        guard !SearchText.tokens(part).isEmpty else { return [] }
        let done = value.dropLast(part.count)
        return suggestSearchPeople(people, query: part).filter(\.rest.isEmpty).map(\.person)
            .filter { $0.email.lowercased() != part }.prefix(limit).map { completion("\(name):\(done)\($0.email)", $0.name ?? $0.email) }
    default: return []
    }
}

private let operatorHelp: [(name: String, detail: String)] = [
    ("from", "Sender’s name or address"), ("to", "Recipient"), ("cc", "In copy"), ("with", "Sender, recipient or in copy"),
    ("subject", "Words in the subject"), ("has", "Has an attachment or an invitation"), ("is", "Unread, starred, from a VIP or a newsletter"), ("in", "A folder or label"),
    ("label", "A folder or label"), ("filename", "Name of an attachment"), ("before", "Before a date"), ("after", "From a date on"),
    ("on", "On a day, in a month or year"), ("older_than", "Older than 7d, 3m or 1y"), ("newer_than", "Newer than 7d, 3m or 1y"),
]
