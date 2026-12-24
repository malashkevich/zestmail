import Foundation

/// A `mailto:` link, RFC 6068. Only what a person would type into a new message is taken from it: a link must not be
/// able to set the sender, attach a file or add other headers.
public struct MailtoURL: Sendable, Hashable {
    public var to: [ParsedAddress] = []
    public var cc: [ParsedAddress] = []
    public var bcc: [ParsedAddress] = []
    public var subject = ""
    /// Plain text, lines are separated by "\n".
    public var body = ""

    /// nil if it is not a `mailto:` link. A link without addresses is valid: "mailto:?subject=…".
    public init?(_ text: String) {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        guard let colon = rest.firstIndex(of: ":"), rest[..<colon].lowercased() == "mailto" else { return nil }
        rest = rest[rest.index(after: colon)...]
        if let fragment = rest.firstIndex(of: "#") { rest = rest[..<fragment] }
        // Nothing of the kind is in the RFC, but such links occur.
        if rest.hasPrefix("//") { rest = rest.dropFirst(2) }

        let parts = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        to = Self.addresses(parts.first ?? "")
        // "&amp;" is what a link copied from the source of a page has.
        let fields = parts.count > 1 ? parts[1].replacingOccurrences(of: "&amp;", with: "&") : ""
        for field in fields.split(separator: "&") {
            guard let equals = field.firstIndex(of: "=") else { continue }
            let value = field[field.index(after: equals)...]
            switch Self.decoded(field[..<equals]).lowercased() {
            case "to": Self.add(Self.addresses(value), to: &to)
            case "cc": Self.add(Self.addresses(value), to: &cc)
            case "bcc": Self.add(Self.addresses(value), to: &bcc)
            case "subject":
                let line = Self.decoded(value)
                subject = MimeParsing.cleanHeaderText(line.contains("=?") ? MimeParsing.decodedWords(line) : line)
            case "body":
                // Several bodies are not forbidden; nothing the author wanted to say should disappear.
                body += (body.isEmpty ? "" : "\n") + Self.lines(Self.decoded(value))
            default: break
            }
        }
    }

    public init?(_ url: URL) { self.init(url.absoluteString) }

    // MARK: -

    /// Split first, then decode: an encoded comma belongs to an address.
    private static func addresses(_ list: some StringProtocol) -> [ParsedAddress] {
        var found: [ParsedAddress] = []
        for item in list.split(separator: ",") {
            let text = MimeParsing.cleanHeaderText(decoded(item))
            // "Name <address>" is not allowed in the address part, but it is in the value of a field.
            if text.hasSuffix(">"), let open = text.lastIndex(of: "<") {
                let email = text[text.index(after: open)...].dropLast().trimmingCharacters(in: .whitespaces)
                let name = text[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                add([ParsedAddress(name: name.isEmpty ? nil : name, email: email)], to: &found)
            } else {
                add([ParsedAddress(email: text)], to: &found)
            }
        }
        return found
    }

    private static func add(_ new: [ParsedAddress], to list: inout [ParsedAddress]) {
        for address in new where address.email.contains("@") && !address.email.contains(where: \.isWhitespace) {
            guard !list.contains(where: { $0.email.caseInsensitiveCompare(address.email) == .orderedSame }) else { continue }
            list.append(address)
        }
    }

    /// "+" stays a plus: unlike in forms, it is not a space here. A broken escape sequence stays as it is.
    private static func decoded(_ text: some StringProtocol) -> String {
        if let decoded = text.removingPercentEncoding { return decoded }
        var bytes: [UInt8] = []
        let source = Array(text.utf8)
        var index = 0
        while index < source.count {
            if source[index] == UInt8(ascii: "%"), index + 2 < source.count,
               let byte = UInt8(String(decoding: source[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                bytes.append(byte)
                index += 3
            } else {
                bytes.append(source[index])
                index += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func lines(_ text: String) -> String {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F) }))
    }
}

extension MailtoURL {
    /// The body as paragraphs for the editor; nil if there is none.
    public var html: String? { MessageSignature.html(body) }
}
