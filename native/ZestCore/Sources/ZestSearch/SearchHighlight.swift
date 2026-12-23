import Foundation

/// Highlighting of matches in text. Diacritics don't get in the way: "eva" marks the whole of "Éva".
///
/// There are only ranges here, and the interface draws them (`AttributedString` in the list, the CSS Custom Highlight API inside `WKWebView`).
public struct SearchHighlighter: Sendable {
    public struct Part: Sendable, Equatable {
        public var text: String
        public var isHit: Bool
        public init(text: String, isHit: Bool) { self.text = text; self.isHit = isHit }
    }

    /// Long words first: of "inv" and "invoice" the longer one is marked.
    private let needles: [WordStart]

    public init(terms: [String]) {
        needles = terms.map(SearchText.fold)
            .stableSorted { $0.utf16.count > $1.utf16.count }
            .filter { !$0.isEmpty }
            .map(WordStart.init(folded:))
    }

    /// Non-overlapping matches in order. The boundaries are between scalars of the source text.
    public func ranges(in text: String) -> [Range<String.Index>] {
        guard !needles.isEmpty, !text.isEmpty else { return [] }
        var folded: [UInt8] = []
        // origins[i] is where the i-th byte of the folded text came from. A mark without its own letter gives
        // no bytes, so it falls inside the match together with the letter before it.
        var origins: [String.Index] = []
        for index in text.unicodeScalars.indices {
            let scalar = text.unicodeScalars[index]
            let piece = scalar.isASCII ? String(scalar).lowercased() : SearchText.fold(String(scalar))
            for byte in piece.utf8 { folded.append(byte); origins.append(index) }
        }
        origins.append(text.endIndex)

        var result: [Range<String.Index>] = []
        // The next occurrence of each word is recomputed only when the search has passed it.
        var upcoming = needles.map { $0.next(in: folded, from: 0) }
        var position = 0
        while true {
            for index in needles.indices {
                if let match = upcoming[index], match.lowerBound < position {
                    upcoming[index] = needles[index].next(in: folded, from: position)
                }
            }
            var best: Range<Int>?
            for case let match? in upcoming where best == nil || match.lowerBound < best!.lowerBound { best = match }
            guard let best else { return result }
            position = best.upperBound
            let start = max(origins[best.lowerBound], result.last?.upperBound ?? text.startIndex)
            let end = origins[best.upperBound]
            if start < end { result.append(start..<end) }
        }
    }

    /// Text cut into ordinary and matched pieces.
    public func parts(of text: String) -> [Part] {
        let hits = ranges(in: text)
        guard !hits.isEmpty else { return [Part(text: text, isHit: false)] }
        var result: [Part] = []
        var done = text.startIndex
        for hit in hits {
            if done < hit.lowerBound { result.append(Part(text: String(text[done..<hit.lowerBound]), isHit: false)) }
            result.append(Part(text: String(text[hit]), isHit: true))
            done = hit.upperBound
        }
        if done < text.endIndex { result.append(Part(text: String(text[done...]), isHit: false)) }
        return result
    }

    /// The same ranges in UTF-16 units, the way `NSAttributedString` and `Range` in the DOM understand them.
    public func utf16Ranges(in text: String) -> [NSRange] {
        ranges(in: text).map { NSRange($0, in: text) }
    }
}
