import Foundation

// The string semantics the whole search rests on. It does not follow Swift habits: comparisons go by
// scalars and UTF-8, because `String.hasPrefix` and `Character` work with graphemes ("한" does not start with
// "하", and "й" is one letter).

/// Folding and tokenizing text. The store must put text passed through `fold` into FTS5: `FullTextQuery`
/// expressions are built from already folded words.
public enum SearchText {
    /// NFD, without diacritics (`\p{M}`), lowercase: "Éva" → "eva", "Отчёт" → "отчет", "й" → "и".
    public static func fold(_ text: some StringProtocol) -> String {
        if let ascii = foldASCII(text) { return ascii }
        var scalars = String.UnicodeScalarView()
        var hasSigma = false
        for scalar in text.unicodeScalars {
            if let single = FoldTable.single(scalar) {
                if single == capitalSigma { hasSigma = true }
                scalars.append(single)
            } else {
                for piece in FoldTable.decompose(scalar) {
                    if piece == capitalSigma { hasSigma = true }
                    scalars.append(piece)
                }
            }
        }
        return hasSigma ? lowercase(String(scalars)) : String(scalars)
    }

    /// JavaScript's `toLowerCase()`. Unlike `lowercased()` it handles the final sigma: "ΟΔΟΣ" → "οδος".
    public static func lowercase(_ text: some StringProtocol) -> String {
        guard text.unicodeScalars.contains(capitalSigma) else { return text.lowercased() }
        let source = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        for (index, scalar) in source.enumerated() {
            if scalar == capitalSigma {
                let before = source[..<index].last { !$0.properties.isCaseIgnorable }
                let after = source[(index + 1)...].first { !$0.properties.isCaseIgnorable }
                let isFinal = before?.properties.isCased == true && after?.properties.isCased != true
                result.append(isFinal ? "\u{3C2}" : "\u{3C3}")
            } else {
                result.append(contentsOf: scalar.properties.lowercaseMapping.unicodeScalars)
            }
        }
        return String(result)
    }

    /// Words of folded text: consecutive `[\p{L}\p{N}]`. Chinese and Japanese are not split into words:
    /// an unbroken string of characters is one word.
    public static func tokens(_ text: some StringProtocol) -> [String] {
        words(fold(text)).map { truncate($0, toUTF16Length: 100) }
    }

    /// Consecutive letters and digits, without folding.
    static func words(_ text: String) -> [String] {
        var result: [String] = []
        forEachWord(text) { result.append(String($0)) }
        return result
    }

    static func wordCount(_ text: String) -> Int {
        var count = 0
        forEachWord(text) { _ in count += 1 }
        return count
    }

    private static func forEachWord(_ text: String, _ body: (Substring) -> Void) {
        let scalars = text.unicodeScalars
        var start: String.Index?
        var index = scalars.startIndex
        while index < scalars.endIndex {
            if isWordScalar(scalars[index]) {
                if start == nil { start = index }
            } else if let from = start {
                body(text[from..<index])
                start = nil
            }
            scalars.formIndex(after: &index)
        }
        if let from = start { body(text[from...]) }
    }

    /// `[\p{L}\p{N}]`. There are no `\p{M}` marks inside a word: folded text no longer has them.
    static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII {
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
            default: return false
            }
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    /// JavaScript's `\s`: unlike Unicode White_Space it includes U+FEFF and does not include U+0085.
    static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: true
        default: false
        }
    }

    static func trim(_ text: some StringProtocol) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !isWhitespace($0) }),
              let last = scalars.lastIndex(where: { !isWhitespace($0) }) else { return "" }
        return String(text[first..<scalars.index(after: last)])
    }

    /// Truncation by length in UTF-16 units. A surrogate pair is not split: it drops out whole.
    static func truncate(_ text: String, toUTF16Length limit: Int) -> String {
        guard text.utf8.count > limit, text.utf16.count > limit else { return text }
        var end = text.utf16.index(text.startIndex, offsetBy: limit)
        while String.Index(end, within: text.unicodeScalars) == nil { end = text.utf16.index(before: end) }
        return String(text[..<end])
    }

    /// The address key: without surrounding spaces, in lowercase.
    static func addressKey(_ address: String) -> String { lowercase(trim(address)) }

    private static func foldASCII(_ text: some StringProtocol) -> String? {
        guard text.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        return text.lowercased()
    }

    private static let capitalSigma: Unicode.Scalar = "\u{3A3}"
}

extension String {
    /// JavaScript's `startsWith`: by codes, not graphemes.
    func hasScalarPrefix(_ prefix: String) -> Bool { utf8.starts(with: prefix.utf8) }
}

/// Folding is per character (except the final sigma), so common alphabets can be computed in advance.
private enum FoldTable {
    /// Latin, Greek, Cyrillic, typography, "№", kana.
    private static let limit: UInt32 = 0x3100
    /// 0 means folding does not give exactly one scalar: such ones are computed on the spot.
    private static let table: [UInt32] = (0..<limit).map { value in
        guard let scalar = Unicode.Scalar(value) else { return 0 }
        let pieces = decompose(scalar)
        return pieces.count == 1 ? pieces[0].value : 0
    }

    static func single(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
        if scalar.value < limit {
            let folded = table[Int(scalar.value)]
            return folded == 0 ? nil : Unicode.Scalar(folded)
        }
        // CJK characters and emoji: no decompositions, no case.
        return switch scalar.value {
        case 0x4E00...0x9FFF, 0x1F300...0x1FAFF: scalar
        default: nil
        }
    }

    static func decompose(_ scalar: Unicode.Scalar) -> [Unicode.Scalar] {
        String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars
            .filter { !isMark($0) }
            // Leave sigma uppercase: its lowercase form depends on its neighbours.
            .flatMap { $0 == "\u{3A3}" ? [$0] : Array($0.properties.lowercaseMapping.unicodeScalars) }
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }
}

/// `localeCompare(…, 'en')` for addresses. For ASCII, a table of the ICU order (punctuation, digits, letters),
/// otherwise the system comparison: it is an order of magnitude slower, and there are thousands of people with
/// equal history.
enum AddressOrder {
    static func precedes(_ a: String, _ b: String) -> Bool {
        var left = a.utf8.makeIterator(), right = b.utf8.makeIterator()
        while true {
            let x = left.next(), y = right.next()
            guard let x else { return y != nil }
            guard let y else { return false }
            guard let i = rank(x), let j = rank(y) else {
                return a.compare(b, locale: Locale(identifier: "en")) == .orderedAscending
            }
            if i != j {
                guard isTableOnly(a), isTableOnly(b) else {
                    return a.compare(b, locale: Locale(identifier: "en")) == .orderedAscending
                }
                return i < j
            }
        }
    }

    private static let ranks: [UInt8?] = {
        var table = [UInt8?](repeating: nil, count: 256)
        let order = #"_-,;:!?.'"()[]{}@*/\&#%`^+<=>|~$0123456789abcdefghijklmnopqrstuvwxyz"#
        for (index, byte) in order.utf8.enumerated() { table[Int(byte)] = UInt8(index) }
        return table
    }()

    private static func rank(_ byte: UInt8) -> UInt8? { ranks[Int(byte)] }
    private static func isTableOnly(_ text: String) -> Bool { text.utf8.allSatisfy { ranks[Int($0)] != nil } }
}

extension Sequence {
    /// A stable sort, like `Array.prototype.sort`: the documentation does not guarantee this for `sorted`.
    func stableSorted(by precedes: (Element, Element) -> Bool) -> [Element] {
        enumerated().sorted { a, b in
            if precedes(a.element, b.element) { return true }
            if precedes(b.element, a.element) { return false }
            return a.offset < b.offset
        }.map(\.element)
    }
}
