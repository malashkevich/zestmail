import Foundation

/// Something the command palette can find: a command, a mailbox, a page of the settings.
public struct CommandText: Sendable {
    fileprivate let title: [[Unicode.Scalar]]
    fileprivate let keywords: [[Unicode.Scalar]]

    /// - Parameter keywords: other words people may type for the same thing. They count for less than the title.
    public init(title: String, keywords: String = "") {
        self.title = Self.words(title)
        self.keywords = Self.words(keywords)
    }

    fileprivate static func words(_ text: String) -> [[Unicode.Scalar]] { SearchText.tokens(text).map { Array($0.unicodeScalars) } }
}

/// What the user has typed. The words may come in any order, unfinished, with a typo, or as the first letters of the title.
public struct CommandQuery: Sendable {
    private let words: [[Unicode.Scalar]]

    public init(_ text: String) { words = CommandText.words(text) }

    public var isEmpty: Bool { words.isEmpty }

    /// How well the text fits; nil: it does not. Every word of the query has to be found.
    public func score(_ text: CommandText) -> Double? {
        guard !words.isEmpty else { return 0 }
        var total = 0.0, places: [Int] = []
        for word in words {
            var best = 0.0, place: Int?
            for (index, candidate) in text.title.enumerated() {
                let found = Self.fit(word, candidate)
                // The same word twice in the title: the one not taken yet.
                if found > best || found == best && found > 0 && place.map(places.contains) == true { best = found; place = index }
            }
            for candidate in text.keywords {
                let found = Self.fit(word, candidate) * Self.keywordShare
                if found > best { best = found; place = nil }
            }
            guard best > 0 else { return initials(text) }
            total += best
            if let place { places.append(place) }
        }
        var score = total / Double(words.count)
        // The title begins with what was typed (a guess at a typo is no such sign), and the words go in the same order.
        if places.first == 0, score >= 80 { score += 8 }
        if places.count == words.count, places == places.sorted() { score += 4 }
        // Of two titles, the one with fewer other words.
        score += 6 * Double(Set(places).count) / Double(max(text.title.count, 1))
        return max(score, initials(text) ?? 0)
    }

    private static let keywordShare = 0.8

    /// "mar" for "Mark as Read": weaker than any real word.
    private func initials(_ text: CommandText) -> Double? {
        guard words.count == 1, words[0].count >= 2, words[0].count <= text.title.count else { return nil }
        return zip(words[0], text.title).allSatisfy { $0 == $1.first } ? 45 : nil
    }

    private static func fit(_ typed: [Unicode.Scalar], _ word: [Unicode.Scalar]) -> Double {
        if typed == word { return 100 }
        if word.starts(with: typed) { return 80 + 15 * Double(typed.count) / Double(word.count) }
        if typed.count >= 3, word.count > typed.count, contains(word, typed) { return 50 }
        let allowed = typed.count >= 8 ? 2 : typed.count >= 4 ? 1 : 0
        guard allowed > 0, typed[0] == word[0] || typed.count >= 5 else { return 0 }
        // Also a typo in a word that is not finished yet.
        let distance = distance(typed, word, limit: allowed)
        guard distance.beginning <= allowed else { return 0 }
        // Of two words equally far away, the whole one is meant: "snet" is "sent", not "settings".
        return 60 - 12 * Double(distance.beginning) + (distance.whole == distance.beginning ? 4 : 0)
    }

    private static func contains(_ word: [Unicode.Scalar], _ part: [Unicode.Scalar]) -> Bool {
        (0...(word.count - part.count)).contains { word[$0...].starts(with: part) }
    }

    /// How many letters have to be changed, added, dropped or swapped with the next one to get the word or its beginning.
    private static func distance(_ typed: [Unicode.Scalar], _ word: [Unicode.Scalar], limit: Int) -> (whole: Int, beginning: Int) {
        guard word.count + limit >= typed.count else { return (.max, .max) }
        var beforeLast: [Int] = [], last = Array(0...word.count)
        for row in 1...typed.count {
            var current = [row]
            for column in stride(from: 1, through: word.count, by: 1) {
                let isSame = typed[row - 1] == word[column - 1]
                var value = min(last[column] + 1, current[column - 1] + 1, last[column - 1] + (isSame ? 0 : 1))
                if row > 1, column > 1, typed[row - 1] == word[column - 2], typed[row - 2] == word[column - 1] {
                    value = min(value, beforeLast[column - 2] + 1)
                }
                current.append(value)
            }
            beforeLast = last
            last = current
        }
        return (last[word.count], last.min() ?? .max)
    }
}

extension CommandQuery {
    /// The address, if that is all that was typed.
    public static func address(in text: String) -> String? { EmailSyntax.isEmail(text) ? SearchText.trim(text) : nil }

    /// The best ones first; equally good ones keep their order.
    /// - Parameter bonus: for example, for what was used recently.
    public func rank<Item>(_ items: [Item], limit: Int = .max, bonus: (Item) -> Double = { _ in 0 }, text: (Item) -> CommandText) -> [Item] {
        let found = items.enumerated().compactMap { index, item in score(text(item)).map { (item: item, score: $0 + bonus(item), index: index) } }
        return found.sorted { ($0.score, $1.index) > ($1.score, $0.index) }.prefix(limit).map(\.item)
    }
}
