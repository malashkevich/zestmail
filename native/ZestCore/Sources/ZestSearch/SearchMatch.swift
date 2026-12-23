import Foundation
import ZestCore

// A message matches when each word of the query starts a word of its header: "dan fri" finds a message from Daniel
// about Friday.

/// The words of a query, for the local search and for the server alike. Punctuation that people put around and between
/// words is not searched for.
public func searchTerms(_ text: String) -> [String] {
    var terms: [String] = [], word = String.UnicodeScalarView()
    for scalar in SearchText.lowercase(text).unicodeScalars + [" "] {
        guard SearchText.isWhitespace(scalar) || queryPunctuation.contains(scalar) else { word.append(scalar); continue }
        // The query is short, so a set is not worth it
        if !word.isEmpty, !terms.contains(where: { $0.unicodeScalars.elementsEqual(word) }) { terms.append(String(word)) }
        if terms.count == maxSearchTerms { break }
        word.removeAll()
    }
    return terms
}

/// More words don't make the result better, but every one costs a pass over the mailbox.
private let maxSearchTerms = 8
private let queryPunctuation = Set("\"'“”‘’,;".unicodeScalars)

/// A folded message header. Folding costs more than comparing, so when typing over a large list it is kept next
/// to the message.
public struct FoldedHeader: Sendable {
    let bytes: [UInt8]

    public init(_ message: SearchableMessage) {
        var parts = [message.subject]
        // The order of the fields does not matter for a match; the line break keeps a word from being glued
        // together from two fields.
        for address in message.participants {
            if let name = address.name { parts.append(name) }
            parts.append(address.email)
        }
        parts.append(message.preview)
        bytes = Array(SearchText.fold(parts.filter { !$0.isEmpty }.joined(separator: "\n")).utf8)
    }
}

/// Checks a message header against the query words.
public struct MailMatcher: Sendable {
    private let needles: [WordStart]

    public init(terms: [String]) { needles = terms.map { WordStart(folded: SearchText.fold($0)) } }

    /// An empty query matches nothing.
    public func matches(_ header: FoldedHeader) -> Bool {
        !needles.isEmpty && needles.allSatisfy { $0.occurs(in: header.bytes) }
    }

    public func matches(_ message: SearchableMessage) -> Bool {
        !needles.isEmpty && matches(FoldedHeader(message))
    }
}

/// Finds a substring not preceded by a letter or a digit: `(?<![\p{L}\p{N}])word`.
struct WordStart: Sendable {
    let needle: [UInt8]

    init(folded: String) { needle = Array(folded.utf8) }

    func occurs(in haystack: [UInt8]) -> Bool { next(in: haystack, from: 0) != nil }

    /// The number of non-overlapping occurrences.
    func count(in haystack: [UInt8]) -> Int {
        var count = 0, position = 0
        while let match = next(in: haystack, from: position) {
            count += 1
            // An empty word (a diacritic alone without a letter) matches itself at every step.
            position = max(match.upperBound, match.lowerBound + 1)
        }
        return count
    }

    func next(in haystack: [UInt8], from start: Int) -> Range<Int>? {
        haystack.withUnsafeBufferPointer { text in
            needle.withUnsafeBufferPointer { word in
                var position = start
                while position + word.count <= text.count {
                    if matches(word, in: text, at: position), !Self.isPrecededByWordScalar(text, position) {
                        return position..<(position + word.count)
                    }
                    position += 1
                }
                return nil
            }
        }
    }

    @inline(__always)
    private func matches(_ word: UnsafeBufferPointer<UInt8>, in text: UnsafeBufferPointer<UInt8>, at position: Int) -> Bool {
        guard let first = word.first else {
            // An empty word sits only on a scalar boundary.
            return position == text.count || text[position] & 0xC0 != 0x80
        }
        guard text[position] == first else { return false }
        var offset = 1
        while offset < word.count {
            if text[position + offset] != word[offset] { return false }
            offset += 1
        }
        return true
    }

    private static func isPrecededByWordScalar(_ text: UnsafeBufferPointer<UInt8>, _ position: Int) -> Bool {
        guard position > 0 else { return false }
        let last = text[position - 1]
        if last < 0x80 { return SearchText.isWordScalar(Unicode.Scalar(last)) }
        var start = position - 1
        while start > 0, text[start] & 0xC0 == 0x80 { start -= 1 }
        let scalar = String(decoding: text[start..<position], as: UTF8.self).unicodeScalars.first
        return scalar.map(SearchText.isWordScalar) ?? false
    }
}
