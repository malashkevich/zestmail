import Foundation

// CSS sanitizing (the style attribute and the <style> element) in a single token pass rather than with regular
// expressions: strings and comments are read as strings and comments, function names are read whole and with
// escapes decoded ("u\72l(" is url(). What we do:
// - @import is removed completely (we don't load external style sheets);
// - url() and src() are checked as an image, cid: is replaced with data:, the rest becomes "none";
// - image(), image-set(), cross-fade(): all URLs inside (both strings and url()) must pass, otherwise the whole
//   function becomes "none";
// - expression() (old IE) becomes "none";
// - comments are replaced with a space, "<" is escaped so that the content of <style> cannot close the element.

struct CssSanitizer {
    let policy: UrlPolicy

    private static let urlFunctions: Set<String> = ["url", "src"]
    private static let imageFunctions: Set<String> = [
        "image", "image-set", "-webkit-image-set", "cross-fade", "-webkit-cross-fade",
    ]
    private static let forbiddenFunctions: Set<String> = ["expression", "-moz-binding", "element", "-moz-element"]

    func clean(_ css: String) -> String {
        var dropped = false
        return clean(Array(css.unicodeScalars)[...], stringsAreURLs: false, dropped: &dropped)
    }

    /// `stringsAreURLs` means we are inside image-set() and the like, where a string is an image address too.
    /// `dropped` is set if at least one URL had to be thrown away.
    private func clean(_ s: ArraySlice<Unicode.Scalar>, stringsAreURLs: Bool, dropped: inout Bool) -> String {
        var out = String.UnicodeScalarView()
        var i = s.startIndex
        let end = s.endIndex

        while i < end {
            let c = s[i]

            // A comment becomes a space: it separates tokens the same way in CSS itself.
            if c == "/", i + 1 < end, s[i + 1] == "*" {
                var j = i + 2
                while j < end, !(s[j] == "*" && j + 1 < end && s[j + 1] == "/") { j += 1 }
                i = min(end, j + 2)
                out.append(" ")
                continue
            }

            if c == "\"" || c == "'" {
                let (raw, value, next) = Self.readString(s, from: i)
                i = next
                if stringsAreURLs {
                    switch policy.image(value) {
                    case .keep(let url): out.append(contentsOf: Self.quoted(url).unicodeScalars)
                    case .drop:
                        dropped = true
                        out.append(contentsOf: "none".unicodeScalars)
                    }
                } else {
                    out.append(contentsOf: Self.escapeAngle(raw).unicodeScalars)
                }
                continue
            }

            if c == "@" {
                let (raw, name, next) = Self.readName(s, from: i + 1)
                if name.lowercased() == "import" {
                    i = Self.skipStatement(s, from: next)
                    if !policy.allowRemote { policy.markBlocked() }
                    continue
                }
                out.append("@")
                out.append(contentsOf: raw.unicodeScalars)
                i = next
                continue
            }

            if Self.isNameChar(c) || (c == "\\" && i + 1 < end && s[i + 1] != "\n" && s[i + 1] != "\r") {
                let (raw, name, next) = Self.readName(s, from: i)
                let lower = name.lowercased()
                if next < end, s[next] == "(" {
                    if Self.urlFunctions.contains(lower) {
                        let (decision, after) = readURLFunction(s, openParen: next)
                        i = after
                        switch decision {
                        case .keep(let url):
                            out.append(contentsOf: "url(\(Self.quoted(url)))".unicodeScalars)
                        case .drop:
                            dropped = true
                            out.append(contentsOf: "none".unicodeScalars)
                        }
                        continue
                    }
                    if Self.imageFunctions.contains(lower) {
                        let close = Self.matchingParen(s, openParen: next)
                        var innerDropped = false
                        let args = clean(s[(next + 1)..<min(close, end)], stringsAreURLs: true, dropped: &innerDropped)
                        i = min(end, close + 1)
                        if innerDropped {
                            dropped = true
                            out.append(contentsOf: "none".unicodeScalars)
                        } else {
                            out.append(contentsOf: "\(lower)(\(args))".unicodeScalars)
                        }
                        continue
                    }
                    if Self.forbiddenFunctions.contains(lower) {
                        let close = Self.matchingParen(s, openParen: next)
                        i = min(end, close + 1)
                        out.append(contentsOf: "none".unicodeScalars)
                        continue
                    }
                }
                out.append(contentsOf: Self.escapeAngle(raw).unicodeScalars)
                i = next
                continue
            }

            if c == "<" {
                out.append(contentsOf: "\\3C ".unicodeScalars)
            } else {
                out.append(c)
            }
            i += 1
        }
        return String(out)
    }

    /// url(...) or src(...) from the position of "(": the decision and the position after ")".
    private func readURLFunction(_ s: ArraySlice<Unicode.Scalar>, openParen: Int) -> (UrlPolicy.Decision, Int) {
        let end = s.endIndex
        var j = openParen + 1
        while j < end, Self.isSpace(s[j]) { j += 1 }
        var value = ""
        if j < end, s[j] == "\"" || s[j] == "'" {
            let (_, decoded, next) = Self.readString(s, from: j)
            value = decoded
            j = next
            while j < end, Self.isSpace(s[j]) { j += 1 }
            guard j < end, s[j] == ")" else {
                // The browser discards a malformed url(), and so do we, just in case.
                return (.drop, Self.matchingParen(s, openParen: openParen) + 1)
            }
            return (policy.image(value), j + 1)
        }
        var raw = String.UnicodeScalarView()
        while j < end, s[j] != ")" {
            if s[j] == "\\", j + 1 < end {
                let (scalar, next) = Self.readEscape(s, from: j)
                raw.append(scalar)
                j = next
                continue
            }
            if s[j] == "\"" || s[j] == "'" || s[j] == "(" {
                return (.drop, Self.matchingParen(s, openParen: openParen) + 1)
            }
            raw.append(s[j])
            j += 1
        }
        value = String(raw).trimmingCharacters(in: .whitespaces)
        if value.contains(where: { $0.isWhitespace }) {
            return (.drop, min(end, j + 1))
        }
        return (policy.image(value), min(end, j + 1))
    }

    // MARK: - CSS lexing

    private static func isSpace(_ c: Unicode.Scalar) -> Bool {
        c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{0C}"
    }

    private static func isNameChar(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: return true
        case 0x80...: return true
        default: return false
        }
    }

    private static func isHex(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x30...0x39, 0x41...0x46, 0x61...0x66: return true
        default: return false
        }
    }

    /// An escape from the position of "\": the character and the position after it.
    private static func readEscape(_ s: ArraySlice<Unicode.Scalar>, from start: Int) -> (Unicode.Scalar, Int) {
        var j = start + 1
        guard j < s.endIndex else { return ("\u{FFFD}", j) }
        if isHex(s[j]) {
            var value: UInt32 = 0
            var count = 0
            while j < s.endIndex, count < 6, isHex(s[j]) {
                value = value * 16 + UInt32(Int(String(s[j]), radix: 16)!)
                j += 1
                count += 1
            }
            if j < s.endIndex, isSpace(s[j]) {
                // "\r\n" after an escape counts as one whitespace.
                if s[j] == "\r", j + 1 < s.endIndex, s[j + 1] == "\n" { j += 1 }
                j += 1
            }
            if value == 0 || value > 0x10FFFF || (0xD800...0xDFFF).contains(value) { return ("\u{FFFD}", j) }
            return (Unicode.Scalar(value) ?? "\u{FFFD}", j)
        }
        return (s[j], j + 1)
    }

    /// A sequence of name characters (with escapes): the raw text, the decoded name, the position after.
    private static func readName(_ s: ArraySlice<Unicode.Scalar>, from start: Int) -> (String, String, Int) {
        var j = start
        var decoded = String.UnicodeScalarView()
        while j < s.endIndex {
            if isNameChar(s[j]) {
                decoded.append(s[j])
                j += 1
            } else if s[j] == "\\", j + 1 < s.endIndex, s[j + 1] != "\n", s[j + 1] != "\r" {
                let (scalar, next) = readEscape(s, from: j)
                decoded.append(scalar)
                j = next
            } else {
                break
            }
        }
        let raw = String(String.UnicodeScalarView(s[start..<j]))
        return (raw, String(decoded), j)
    }

    /// A quoted string: the raw text (with quotes), the decoded value, the position after. An unclosed string
    /// ends at a line break or at the end, as in CSS.
    private static func readString(_ s: ArraySlice<Unicode.Scalar>, from start: Int) -> (String, String, Int) {
        let quote = s[start]
        var j = start + 1
        var value = String.UnicodeScalarView()
        while j < s.endIndex {
            let c = s[j]
            if c == quote {
                j += 1
                break
            }
            if c == "\n" { break }
            if c == "\\" {
                if j + 1 < s.endIndex, s[j + 1] == "\n" {
                    j += 2
                    continue
                }
                let (scalar, next) = readEscape(s, from: j)
                value.append(scalar)
                j = next
                continue
            }
            value.append(c)
            j += 1
        }
        var raw = String(String.UnicodeScalarView(s[start..<j]))
        if !raw.hasSuffix(String(quote)) || raw.count == 1 { raw += String(quote) }
        return (raw, String(value), j)
    }

    /// The position of the ")" matching the "(" at `openParen`, taking strings into account; the end if there
    /// is no match.
    private static func matchingParen(_ s: ArraySlice<Unicode.Scalar>, openParen: Int) -> Int {
        var depth = 0
        var j = openParen
        while j < s.endIndex {
            let c = s[j]
            if c == "\"" || c == "'" {
                j = readString(s, from: j).2
                continue
            }
            if c == "\\" {
                j += 2
                continue
            }
            if c == "(" { depth += 1 }
            if c == ")" {
                depth -= 1
                if depth == 0 { return j }
            }
            j += 1
        }
        return s.endIndex
    }

    /// The end of an @import rule: after ";" outside strings, or the end of the text.
    private static func skipStatement(_ s: ArraySlice<Unicode.Scalar>, from start: Int) -> Int {
        var j = start
        while j < s.endIndex {
            let c = s[j]
            if c == "\"" || c == "'" {
                j = readString(s, from: j).2
                continue
            }
            if c == "(" {
                j = min(s.endIndex, matchingParen(s, openParen: j) + 1)
                continue
            }
            if c == ";" { return j + 1 }
            if c == "{" || c == "}" { return j }
            j += 1
        }
        return j
    }

    /// A CSS string in double quotes.
    static func quoted(_ value: String) -> String {
        var out = "\""
        for c in value.unicodeScalars {
            switch c {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\A "
            case "\r": out += "\\D "
            case "<": out += "\\3C "
            default: out.unicodeScalars.append(c)
            }
        }
        return out + "\""
    }

    private static func escapeAngle(_ raw: String) -> String {
        raw.contains("<") ? raw.replacingOccurrences(of: "<", with: "\\3C ") : raw
    }
}

