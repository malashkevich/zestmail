import Foundation

// Decoding of HTML character references (&amp;, &#39;, &#x41;). The table of named entities is a common subset
// of HTML5: an unknown entity stays text and is escaped on output, so the browser sees exactly what we saw.
// This matters for security: URLs are checked by their decoded value ("jav&#x61;script:" is caught as
// javascript:).

enum HtmlEntities {
    /// Decodes entities in text. `inAttribute` turns on the HTML5 rule: a legacy entity without ";" in an
    /// attribute value is not decoded if a letter, a digit or "=" follows it.
    static func decode(_ input: String, inAttribute: Bool = false) -> String {
        guard input.contains("&") else { return input }
        let scalars = Array(input.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c != "&" {
                out.append(c)
                i += 1
                continue
            }
            if let (decoded, length) = decodeReference(scalars, at: i, inAttribute: inAttribute) {
                out.append(contentsOf: decoded.unicodeScalars)
                i += length
            } else {
                out.append(c)
                i += 1
            }
        }
        return String(out)
    }

    /// A reference starting with "&" at `start`: the decoded text and how many characters it took.
    private static func decodeReference(_ s: [Unicode.Scalar], at start: Int, inAttribute: Bool) -> (String, Int)? {
        var i = start + 1
        guard i < s.count else { return nil }
        if s[i] == "#" {
            i += 1
            var hex = false
            if i < s.count, s[i] == "x" || s[i] == "X" {
                hex = true
                i += 1
            }
            let digitsStart = i
            var value: UInt32 = 0
            var overflow = false
            while i < s.count {
                let d = s[i]
                let digit: UInt32?
                switch d.value {
                case 0x30...0x39: digit = d.value - 0x30
                case 0x41...0x46 where hex: digit = d.value - 0x41 + 10
                case 0x61...0x66 where hex: digit = d.value - 0x61 + 10
                default: digit = nil
                }
                guard let digit else { break }
                if !overflow {
                    let next = UInt64(value) * (hex ? 16 : 10) + UInt64(digit)
                    if next > 0x10FFFF { overflow = true } else { value = UInt32(next) }
                }
                i += 1
            }
            guard i > digitsStart else { return nil }
            if i < s.count, s[i] == ";" { i += 1 }
            return (String(numericCharacter(overflow ? 0x110000 : value)), i - start)
        }

        let nameStart = i
        while i < s.count, isAlnum(s[i]) { i += 1 }
        guard i > nameStart else { return nil }
        let name = String(String.UnicodeScalarView(s[nameStart..<i]))
        if i < s.count, s[i] == ";", let value = named[name] {
            return (value, i + 1 - start)
        }
        // Without ";" HTML5 recognizes only legacy names and takes the longest matching beginning.
        var prefix = name
        while !prefix.isEmpty {
            if legacy.contains(prefix), let value = named[prefix] {
                let end = nameStart + prefix.unicodeScalars.count
                if inAttribute, end < s.count, isAlnum(s[end]) || s[end] == "=" { return nil }
                return (value, end - start)
            }
            prefix.removeLast()
        }
        return nil
    }

    private static func isAlnum(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        default: return false
        }
    }

    /// A numeric reference by HTML5 rules: 0, surrogates and values beyond Unicode give U+FFFD, 0x80–0x9F are
    /// read as windows-1252.
    private static func numericCharacter(_ value: UInt32) -> Character {
        if value == 0 || value > 0x10FFFF || (0xD800...0xDFFF).contains(value) {
            return "\u{FFFD}"
        }
        if (0x80...0x9F).contains(value), let mapped = windows1252[value] {
            return Character(Unicode.Scalar(mapped)!)
        }
        return Unicode.Scalar(value).map(Character.init) ?? "\u{FFFD}"
    }

    private static let windows1252: [UInt32: UInt32] = [
        0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E, 0x85: 0x2026, 0x86: 0x2020, 0x87: 0x2021,
        0x88: 0x02C6, 0x89: 0x2030, 0x8A: 0x0160, 0x8B: 0x2039, 0x8C: 0x0152, 0x8E: 0x017D, 0x91: 0x2018,
        0x92: 0x2019, 0x93: 0x201C, 0x94: 0x201D, 0x95: 0x2022, 0x96: 0x2013, 0x97: 0x2014, 0x98: 0x02DC,
        0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A, 0x9C: 0x0153, 0x9E: 0x017E, 0x9F: 0x0178,
    ]

    private static let legacy: Set<String> = [
        "amp", "AMP", "lt", "LT", "gt", "GT", "quot", "QUOT", "nbsp", "copy", "COPY", "reg", "REG",
        "laquo", "raquo", "middot", "deg", "plusmn", "times", "divide", "para", "sect", "shy", "cent",
        "pound", "yen", "euml", "uuml", "ouml", "auml", "eacute", "egrave", "aacute", "agrave",
    ]

    private static let named: [String: String] = [
        "amp": "&", "AMP": "&", "lt": "<", "LT": "<", "gt": ">", "GT": ">", "quot": "\"", "QUOT": "\"",
        "apos": "'", "nbsp": "\u{00A0}", "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}",
        "zwnj": "\u{200C}", "zwj": "\u{200D}", "lrm": "\u{200E}", "rlm": "\u{200F}", "shy": "\u{00AD}",
        "copy": "©", "COPY": "©", "reg": "®", "REG": "®", "trade": "™", "hellip": "…", "mdash": "—",
        "ndash": "–", "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“", "rdquo": "”", "bdquo": "„",
        "laquo": "«", "raquo": "»", "lsaquo": "‹", "rsaquo": "›", "bull": "•", "middot": "·", "prime": "′",
        "Prime": "″", "dagger": "†", "Dagger": "‡", "permil": "‰", "euro": "€", "pound": "£", "yen": "¥",
        "cent": "¢", "curren": "¤", "deg": "°", "plusmn": "±", "times": "×", "divide": "÷", "micro": "µ",
        "para": "¶", "sect": "§", "iexcl": "¡", "iquest": "¿", "ordf": "ª", "ordm": "º", "sup1": "¹",
        "sup2": "²", "sup3": "³", "frac14": "¼", "frac12": "½", "frac34": "¾", "not": "¬", "macr": "¯",
        "acute": "´", "cedil": "¸", "uml": "¨", "brvbar": "¦", "larr": "←", "rarr": "→", "uarr": "↑",
        "darr": "↓", "harr": "↔", "rArr": "⇒", "lArr": "⇐", "hArr": "⇔", "minus": "−", "le": "≤",
        "ge": "≥", "ne": "≠", "asymp": "≈", "infin": "∞", "check": "✓", "star": "☆", "hearts": "♥",
        "Agrave": "À", "Aacute": "Á", "Acirc": "Â", "Atilde": "Ã", "Auml": "Ä", "Aring": "Å", "AElig": "Æ",
        "Ccedil": "Ç", "Egrave": "È", "Eacute": "É", "Ecirc": "Ê", "Euml": "Ë", "Igrave": "Ì", "Iacute": "Í",
        "Icirc": "Î", "Iuml": "Ï", "ETH": "Ð", "Ntilde": "Ñ", "Ograve": "Ò", "Oacute": "Ó", "Ocirc": "Ô",
        "Otilde": "Õ", "Ouml": "Ö", "Oslash": "Ø", "Ugrave": "Ù", "Uacute": "Ú", "Ucirc": "Û", "Uuml": "Ü",
        "Yacute": "Ý", "THORN": "Þ", "szlig": "ß", "agrave": "à", "aacute": "á", "acirc": "â", "atilde": "ã",
        "auml": "ä", "aring": "å", "aelig": "æ", "ccedil": "ç", "egrave": "è", "eacute": "é", "ecirc": "ê",
        "euml": "ë", "igrave": "ì", "iacute": "í", "icirc": "î", "iuml": "ï", "eth": "ð", "ntilde": "ñ",
        "ograve": "ò", "oacute": "ó", "ocirc": "ô", "otilde": "õ", "ouml": "ö", "oslash": "ø", "ugrave": "ù",
        "uacute": "ú", "ucirc": "û", "uuml": "ü", "yacute": "ý", "thorn": "þ", "yuml": "ÿ", "OElig": "Œ",
        "oelig": "œ", "Scaron": "Š", "scaron": "š", "Yuml": "Ÿ", "fnof": "ƒ", "circ": "ˆ", "tilde": "˜",
        "Alpha": "Α", "Beta": "Β", "Gamma": "Γ", "Delta": "Δ", "Omega": "Ω", "alpha": "α", "beta": "β",
        "gamma": "γ", "delta": "δ", "pi": "π", "sigma": "σ", "omega": "ω", "lambda": "λ", "mu": "μ",
        "Tab": "\t", "NewLine": "\n", "colon": ":", "sol": "/", "bsol": "\\", "lpar": "(", "rpar": ")",
        "period": ".", "comma": ",", "excl": "!", "quest": "?", "num": "#", "percnt": "%", "equals": "=",
        "semi": ";", "lowbar": "_", "lsqb": "[", "rsqb": "]", "lcub": "{", "rcub": "}", "verbar": "|",
        "grave": "`", "Hat": "^", "ast": "*", "plus": "+", "commat": "@", "dollar": "$",
    ]
}
