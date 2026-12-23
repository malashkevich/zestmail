import ZestCore
import Foundation

// Parsing of header values that Gmail returns with format=metadata. Gmail usually decodes encoded words itself,
// but not always (malformed messages, some senders), so we decode again: this changes nothing in an already
// decoded string.

enum EncodedWords {
    /// Decodes RFC 2047 words (=?charset?B|Q?...?=). Spaces between adjacent words are dropped, and the bytes
    /// of adjacent words in the same charset are joined before decoding, so that a multibyte character split
    /// between words does not break.
    static func decode(_ input: String) -> String {
        guard input.contains("=?") else { return input }
        let pattern = /=\?([^?\s]+)\?([BbQq])\?([^?\s]*)\?=/
        var output = ""
        var cursor = input.startIndex
        var pending: (charset: String, bytes: [UInt8])?

        func flush() {
            if let current = pending { output += string(from: current.bytes, charset: current.charset) }
            pending = nil
        }

        for match in input.matches(of: pattern) {
            let gap = input[cursor..<match.range.lowerBound]
            if pending == nil || !gap.allSatisfy(\.isWhitespace) {
                flush()
                output += gap
            }
            cursor = match.range.upperBound
            // RFC 2231: charset*language
            let charset = String(match.1.split(separator: "*").first ?? match.1).lowercased()
            let text = String(match.3)
            let bytes = match.2.lowercased() == "b" ? base64Bytes(text) : quotedPrintableBytes(text)
            guard let bytes else {
                flush()
                output += match.0
                continue
            }
            if pending?.charset == charset {
                pending?.bytes += bytes
            } else {
                flush()
                pending = (charset, bytes)
            }
        }
        flush()
        output += input[cursor...]
        return output
    }

    private static func base64Bytes(_ text: String) -> [UInt8]? {
        var padded = text
        while padded.count % 4 != 0 { padded += "=" }
        return Data(base64Encoded: padded).map { [UInt8]($0) }
    }

    private static func quotedPrintableBytes(_ text: String) -> [UInt8]? {
        var result: [UInt8] = []
        let ascii = Array(text.utf8)
        var index = 0
        while index < ascii.count {
            let byte = ascii[index]
            if byte == UInt8(ascii: "_") {
                result.append(0x20)
            } else if byte == UInt8(ascii: "="), index + 2 < ascii.count,
                      let value = UInt8(String(decoding: ascii[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                result.append(value)
                index += 2
            } else {
                result.append(byte)
            }
            index += 1
        }
        return result
    }

    static func string(from bytes: [UInt8], charset: String) -> String {
        let data = Data(bytes)
        if let encoding = stringEncoding(charset), let text = String(data: data, encoding: encoding) {
            return text
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    static func stringEncoding(_ charset: String) -> String.Encoding? {
        switch charset {
        case "utf-8", "utf8": return .utf8
        case "us-ascii", "ascii": return .utf8
        default:
            let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            guard cf != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        }
    }
}

enum HeaderText {
    /// A header value for display: without line breaks and with encoded words decoded.
    static func decode(_ value: String) -> String {
        let unfolded = value
            .replacingOccurrences(of: "\r\n", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        return EncodedWords.decode(unfolded).trimmingCharacters(in: .whitespaces)
    }

    /// Identifiers from Message-ID, In-Reply-To, References as they are in the message, with angle brackets.
    static func messageIDs(_ value: String) -> [String] {
        let pattern = /<[^<>\s]+>/
        // Without angle brackets, the same as ZestMime returns, otherwise threads won't be stitched together
        let bracketed = value.matches(of: pattern).map { String($0.0.dropFirst().dropLast()) }
        if !bracketed.isEmpty { return bracketed }
        return value.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

enum AddressParser {
    /// An RFC 5322 address list: quoted names with commas, comments, groups, encoded words.
    static func parse(_ raw: String) -> [EmailAddress] {
        let value = raw.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        var items = splitTopLevel(value)
        // Gmail may have already decoded the name "Doe, John" without quotes: a piece without @ is attached to
        // the next one
        var merged: [String] = []
        var carry = ""
        for item in items {
            let joined = carry.isEmpty ? item : carry + "," + item
            if joined.contains("@") || joined.contains("<") {
                merged.append(joined)
                carry = ""
            } else {
                carry = joined
            }
        }
        items = merged
        return items.compactMap(address(from:))
    }

    /// Splits at commas and semicolons outside quotes, parentheses and angle brackets; a group name ("Team:")
    /// is dropped.
    private static func splitTopLevel(_ value: String) -> [String] {
        var items: [String] = []
        var current = ""
        var inQuote = false
        var escaped = false
        var commentDepth = 0
        var inAngle = false
        for character in value {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if (inQuote || commentDepth > 0) && character == "\\" {
                current.append(character)
                escaped = true
                continue
            }
            if inQuote {
                if character == "\"" { inQuote = false }
                current.append(character)
                continue
            }
            if commentDepth > 0 {
                if character == "(" { commentDepth += 1 }
                if character == ")" { commentDepth -= 1 }
                current.append(character)
                continue
            }
            switch character {
            case "\"":
                inQuote = true
                current.append(character)
            case "(":
                commentDepth = 1
                current.append(character)
            case "<":
                inAngle = true
                current.append(character)
            case ">":
                inAngle = false
                current.append(character)
            case ":" where !inAngle:
                // The start of a group: everything before the colon is its name
                current = ""
            case "," where !inAngle, ";" where !inAngle:
                items.append(current)
                current = ""
            default:
                current.append(character)
            }
        }
        items.append(current)
        return items.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func address(from item: String) -> EmailAddress? {
        var phrase = ""
        var angle: String?
        var comment = ""
        var inQuote = false
        var escaped = false
        var commentDepth = 0
        var angleBuffer: String?
        for character in item {
            if escaped {
                if commentDepth > 0 { comment.append(character) } else { phrase.append(character) }
                escaped = false
                continue
            }
            if character == "\\" && (inQuote || commentDepth > 0) {
                escaped = true
                continue
            }
            if commentDepth > 0 {
                if character == "(" { commentDepth += 1 }
                if character == ")" { commentDepth -= 1; if commentDepth == 0 { continue } }
                comment.append(character)
                continue
            }
            if inQuote {
                if character == "\"" { inQuote = false } else { phrase.append(character) }
                continue
            }
            if angleBuffer != nil {
                if character == ">" { angle = angleBuffer; angleBuffer = nil } else { angleBuffer?.append(character) }
                continue
            }
            switch character {
            case "\"": inQuote = true
            case "(": commentDepth = 1
            case "<": angleBuffer = ""
            default: phrase.append(character)
            }
        }
        if let unclosed = angleBuffer { angle = unclosed }

        let email: String
        var name: String?
        if let angle {
            email = angle.trimmingCharacters(in: .whitespaces)
            name = phrase
        } else {
            email = phrase.trimmingCharacters(in: .whitespaces)
            name = nil
        }
        guard !email.isEmpty else { return nil }
        if name.map({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? true {
            let trimmedComment = comment.trimmingCharacters(in: .whitespaces)
            name = trimmedComment.isEmpty ? nil : trimmedComment
        }
        let decodedName = name.map { HeaderText.decode($0).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return EmailAddress(name: (decodedName?.isEmpty ?? true) ? nil : decodedName, email: email)
    }
}

enum HTMLEntities {
    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "hellip": "…", "mdash": "—", "ndash": "–", "laquo": "«", "raquo": "»",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "copy": "©", "reg": "®", "trade": "™",
    ]

    /// Gmail's `snippet` comes with HTML entities (&#39;, &quot;, &amp;).
    static func decode(_ input: String) -> String {
        guard input.contains("&") else { return input }
        let pattern = /&(#[xX][0-9a-fA-F]{1,6}|#[0-9]{1,7}|[a-zA-Z]{2,8});/
        return input.replacing(pattern) { match -> String in
            let body = String(match.1)
            if body.hasPrefix("#") {
                let isHex = body.dropFirst().first.map { $0 == "x" || $0 == "X" } ?? false
                let digits = body.dropFirst(isHex ? 2 : 1)
                if let code = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(code), code != 0 {
                    return String(Character(scalar))
                }
                return String(match.0)
            }
            return named[body] ?? String(match.0)
        }
    }
}
