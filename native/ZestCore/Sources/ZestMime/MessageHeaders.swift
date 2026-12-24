import Foundation

/// The header block of a raw message as it is written there: the order and repeated fields matter for the trace and
/// authentication fields, which the parsed message does not keep.
public struct MessageHeaders: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public var name: String
        /// Unfolded, not decoded any further.
        public var value: String
        public init(name: String, value: String) { self.name = name; self.value = value }
    }

    /// Top to bottom. Every server adds its own on top.
    public var fields: [Field]

    public init(fields: [Field]) { self.fields = fields }

    /// Never fails: lines that are not header fields are skipped.
    public init(raw: Data) {
        fields = []
        for line in Self.text(of: raw).split(whereSeparator: \.isNewline) {
            if let first = line.first, first == " " || first == "\t" {
                guard !fields.isEmpty else { continue }
                fields[fields.count - 1].value += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !name.contains(where: \.isWhitespace) else { continue }
                fields.append(Field(name: name, value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
            }
        }
    }

    /// The header block as text, up to the empty line, with its folding.
    public static func text(of raw: Data) -> String {
        let ends = [Data("\r\n\r\n".utf8), Data("\n\n".utf8)].compactMap { raw.range(of: $0)?.lowerBound }
        let block = raw[raw.startIndex..<(ends.min() ?? raw.endIndex)]
        return String(data: block, encoding: .utf8) ?? String(data: block, encoding: .isoLatin1) ?? ""
    }

    /// All values of a field, top to bottom. The name in any case.
    public subscript(name: String) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    /// Without comments in parentheses, which nest. A parenthesis inside a quoted string or angle brackets is text.
    static func withoutComments(_ value: String) -> String {
        var out = "", depth = 0, isQuoted = false, isBracketed = false, isEscaped = false
        for character in value {
            if isEscaped {
                isEscaped = false
                if depth == 0 { out.append(character) }
                continue
            }
            switch character {
            case "\\" where depth > 0 || isQuoted:
                isEscaped = true
                if depth == 0 { out.append(character) }
                continue
            case "\"" where depth == 0 && !isBracketed: isQuoted.toggle()
            case "<" where depth == 0 && !isQuoted: isBracketed = true
            case ">" where depth == 0 && !isQuoted: isBracketed = false
            case "(" where !isQuoted && !isBracketed: depth += 1; continue
            case ")" where depth > 0: depth -= 1; continue
            default: break
            }
            if depth == 0 { out.append(character) }
        }
        return out
    }
}
