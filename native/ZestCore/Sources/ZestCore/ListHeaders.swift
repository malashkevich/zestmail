import Foundation

/// What the header of a message says about mailing lists: enough to find the lists and bulk senders of a mailbox without
/// reading the messages. How to unsubscribe safely takes the whole header, see `UnsubscribeOffer`.
public struct ListHeaders: Sendable, Hashable {
    /// The fields a backend asks its server for.
    public static let fields = ["List-Id", "List-Unsubscribe", "Precedence", "Auto-Submitted"]

    /// `List-Id` without its description, lowercase. The same value as `UnsubscribeOffer.listID`.
    public var listID: String?
    /// There is a link to unsubscribe with.
    public var offersUnsubscribe: Bool
    /// Sent to many people at once: by a mailing list, or marked as bulk mail. An automatic answer is not, whatever it
    /// says about its precedence.
    public var isBulk: Bool

    public init(listID: String? = nil, offersUnsubscribe: Bool = false, isBulk: Bool = false) {
        self.listID = listID; self.offersUnsubscribe = offersUnsubscribe; self.isBulk = isBulk
    }

    /// - Parameter values: all values of a field, top to bottom; the name is one of `fields`.
    public init(_ values: (String) -> [String]) {
        listID = values("List-Id").first.flatMap(Self.identifier)
        offersUnsubscribe = values("List-Unsubscribe").contains { value in
            let links = value.filter { !$0.isWhitespace }.lowercased()
            return ["<https://", "<http://", "<mailto:"].contains(where: links.contains)
        }
        func word(_ field: String) -> String {
            (values(field).first ?? "").prefix { $0 != ";" && $0 != "(" }.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let isAnswer = word("Auto-Submitted") == "auto-replied"
        isBulk = !isAnswer && (listID != nil || offersUnsubscribe || ["bulk", "list", "junk"].contains(word("Precedence")))
    }

    /// What is in the last angle brackets outside of comments, or the whole value if there are none.
    static func identifier(_ value: String) -> String? {
        var text = "", depth = 0, isQuoted = false, isBracketed = false
        for character in value {
            switch character {
            case "\"" where depth == 0 && !isBracketed: isQuoted.toggle()
            case "<" where depth == 0 && !isQuoted: isBracketed = true
            case ">" where depth == 0 && !isQuoted: isBracketed = false
            case "(" where !isQuoted && !isBracketed: depth += 1; continue
            case ")" where depth > 0: depth -= 1; continue
            default: break
            }
            if depth == 0 { text.append(character) }
        }
        if let open = text.lastIndex(of: "<"), let close = text[open...].firstIndex(of: ">") {
            text = String(text[text.index(after: open)..<close])
        }
        let clean = text.filter { !$0.isWhitespace }.lowercased()
        return clean.isEmpty ? nil : clean
    }
}
