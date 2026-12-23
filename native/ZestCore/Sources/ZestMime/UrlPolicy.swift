import Foundation

// Which URLs may stay in a message. A list of what is allowed, not of what is forbidden: images are only what
// the message carries itself (data:image, cid: → data:), and remote http(s) if the user allowed it. Relative
// URLs are always dropped: they have nothing to be relative to. Links (<a href>) are only http, https, mailto,
// tel and "#" anchors.

final class UrlPolicy {
    let allowRemote: Bool
    /// cid in lowercase → a ready data: URL.
    private let inlineImages: [String: String]
    /// A remote image was dropped that "show images" will bring back.
    private(set) var blockedRemote = false

    init(allowRemote: Bool, inlineImages: [String: String]) {
        self.allowRemote = allowRemote
        self.inlineImages = inlineImages
    }

    /// Something was dropped that "show images" will bring back (for example, @import).
    func markBlocked() { blockedRemote = true }

    enum Decision: Equatable {
        case keep(String)
        case drop
    }

    /// How a parser reads a URL: tabs and line breaks inside are ignored, as are leading control characters and
    /// spaces.
    static func normalize(_ value: String) -> String {
        var scalars = value.unicodeScalars.filter { $0 != "\t" && $0 != "\n" && $0 != "\r" }[...]
        while let first = scalars.first, first.value <= 0x20 { scalars.removeFirst() }
        while let last = scalars.last, last.value <= 0x20 { scalars.removeLast() }
        return String(String.UnicodeScalarView(scalars))
    }

    /// A URL that will load as an image (src, background, srcset, url() in CSS).
    func image(_ raw: String) -> Decision {
        let url = Self.normalize(raw)
        if url.isEmpty { return .drop }
        let lower = url.lowercased()
        if lower.hasPrefix("cid:") {
            let cid = String(url.dropFirst(4))
            let key = cid.lowercased()
            if let data = inlineImages[key] ?? inlineImages[key.removingPercentEncoding ?? key] {
                return .keep(data)
            }
            return .drop
        }
        if lower.hasPrefix("data:") {
            return lower.hasPrefix("data:image/") ? .keep(url) : .drop
        }
        if let remote = Self.absoluteRemote(url) {
            if allowRemote { return .keep(remote) }
            blockedRemote = true
            return .drop
        }
        return .drop
    }

    /// A link address: where the app will open the browser or mail.
    func link(_ raw: String) -> Decision {
        let url = Self.normalize(raw)
        if url.isEmpty { return .drop }
        if url.hasPrefix("#") { return .keep(url) }
        if let remote = Self.absoluteRemote(url) { return .keep(remote) }
        guard let scheme = Self.scheme(of: url) else { return .drop }
        switch scheme {
        case "mailto", "tel": return .keep(url)
        default: return .drop
        }
    }

    /// http(s)://, and also "//host" and variants with backslashes (the browser treats them as the same
    /// scheme). Returns the canonical form: the scheme in lowercase, exactly "//".
    static func absoluteRemote(_ url: String) -> String? {
        let lower = url.lowercased()
        var scheme = "https:"
        var rest = Substring(url)
        if lower.hasPrefix("https:") {
            rest = rest.dropFirst(6)
        } else if lower.hasPrefix("http:") {
            scheme = "http:"
            rest = rest.dropFirst(5)
        }
        var slashes = 0
        while let first = rest.first, first == "/" || first == "\\" {
            rest = rest.dropFirst()
            slashes += 1
        }
        guard slashes >= 2, !rest.isEmpty else { return nil }
        return scheme + "//" + rest
    }

    /// The URL scheme in lowercase; nil means the URL is relative or the scheme is written incorrectly.
    static func scheme(of url: String) -> String? {
        guard let colon = url.firstIndex(of: ":") else { return nil }
        let candidate = url[..<colon]
        guard let first = candidate.unicodeScalars.first,
              (0x41...0x5A).contains(first.value) || (0x61...0x7A).contains(first.value) else { return nil }
        for c in candidate.unicodeScalars {
            let ok = (0x41...0x5A).contains(c.value) || (0x61...0x7A).contains(c.value)
                || (0x30...0x39).contains(c.value) || c == "+" || c == "-" || c == "."
            if !ok { return nil }
        }
        return candidate.lowercased()
    }

    /// srcset candidates with descriptors ("a.png 2x"); data: URLs can contain commas.
    static func srcsetCandidates(_ value: String) -> [(url: String, descriptor: String)] {
        let s = Array(value.unicodeScalars)
        var result: [(String, String)] = []
        var i = 0
        func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{0C}" }
        func str(_ a: Int, _ b: Int) -> String { String(String.UnicodeScalarView(s[a..<b])) }
        while i < s.count {
            while i < s.count, isSpace(s[i]) || s[i] == "," { i += 1 }
            if i >= s.count { break }
            let from = i
            while i < s.count, !isSpace(s[i]) { i += 1 }
            var url = str(from, i)
            if url.hasSuffix(",") {
                while url.hasSuffix(",") { url.removeLast() }
                result.append((url, ""))
                continue
            }
            let descriptorStart = i
            var depth = 0
            while i < s.count, depth > 0 || s[i] != "," {
                if s[i] == "(" { depth += 1 } else if s[i] == ")" { depth = max(0, depth - 1) }
                i += 1
            }
            result.append((url, str(descriptorStart, i).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return result
    }
}
