import Foundation

/// Finds out whether the user says in the message that something is attached, in English or in Russian.
public enum AttachmentMention {
    /// - Parameter body: the HTML of the editor, without the quoted message. Quotes inside it and the signature don't count.
    public static func isPresent(in body: String) -> Bool {
        isPresent(inText: PlainText.from(html: withoutQuotes(MessageSignature.removed(from: body))))
    }

    static func isPresent(inText text: String) -> Bool {
        text.split(whereSeparator: \.isWhitespace).contains { chunk in
            // "attachment" in a link or an address says nothing about this message.
            guard !chunk.contains("://"), !chunk.contains("@"), !chunk.lowercased().hasPrefix("www.") else { return false }
            return chunk.split { !$0.isLetter }.contains { isMention($0.lowercased().replacingOccurrences(of: "ё", with: "е")) }
        }
    }

    private static func isMention(_ word: String) -> Bool {
        english.contains(word) || russian.contains(word) || russianStems.contains { stem in
            word.hasPrefix(stem.start) && stem.endings.contains(String(word.dropFirst(stem.start.count)))
        }
    }

    private static let english: Set<String> = ["attach", "attached", "attaches", "attaching", "attachment", "attachments", "enclosed", "enclosing"]

    private static let russian: Set<String> = [
        "прикрепляю", "прикрепляем", "прикреплю", "прикрепим", "прикрепил", "прикрепила", "прикрепили",
        "прилагаю", "прилагаем", "приложил", "приложила", "приложили", "прилагается", "прилагаются",
        "вкладываю", "вложил", "вложила", "вложили",
        // Only the short forms and the participles: "приложение" is mostly an app.
        "приложен", "приложена", "приложено", "приложены", "вложен", "вложена", "вложено", "вложены",
        "прикреплен", "прикреплена", "прикреплено", "прикреплены",
    ]

    private static let russianStems: [(start: String, endings: Set<String>)] = [
        ("вложени", ["е", "я", "ю", "ем", "и", "й", "ям", "ями", "ях"]),
        ("прикрепленн", ["ый", "ая", "ое", "ые", "ого", "ой", "ому", "ую", "ым", "ом", "ых", "ыми"]),
        ("приложенн", ["ый", "ая", "ое", "ые", "ого", "ой", "ому", "ую", "ым", "ом", "ых", "ыми"]),
    ]

    private static func withoutQuotes(_ html: String) -> String {
        var result = "", depth = 0, position = html.startIndex
        while let tag = html.range(of: "</?blockquote(?=[\\s>/])[^>]*>", options: [.regularExpression, .caseInsensitive], range: position..<html.endIndex) {
            if depth == 0 { result += html[position..<tag.lowerBound] + " " }
            depth = html[tag].hasPrefix("</") ? max(depth - 1, 0) : depth + 1
            position = tag.upperBound
        }
        return depth == 0 ? result + html[position...] : result
    }
}
