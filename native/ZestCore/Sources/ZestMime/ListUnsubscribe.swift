import Foundation

/// How a mailing list lets its readers leave: `List-Unsubscribe` (RFC 2369) and `List-Unsubscribe-Post` (RFC 8058).
public struct ListUnsubscribe: Sendable, Hashable {
    /// Whether the message may be answered with the POST request of RFC 8058, which unsubscribes at once.
    public enum OneClick: Sendable, Hashable {
        /// Not offered, or offered in a message whose signature is broken or does not cover the offer: anyone could have
        /// written that.
        case unavailable
        /// The signature covers the offer, but the receiving server does not say whether it is valid.
        case unverified
        case verified
    }

    /// The page, or the address for the POST request.
    public var web: URL?
    /// A `mailto:` link, see `MailtoURL`.
    public var mail: URL?
    /// Always `unavailable` without an HTTPS `web`.
    public var oneClick: OneClick
    /// `List-Id` without its description, lowercase.
    public var listID: String?

    public init(web: URL? = nil, mail: URL? = nil, oneClick: OneClick = .unavailable, listID: String? = nil) {
        self.web = web; self.mail = mail; self.oneClick = oneClick; self.listID = listID
    }

    /// nil if the message has no usable way to unsubscribe.
    public init?(_ headers: MessageHeaders) {
        let links = headers["List-Unsubscribe"].flatMap(Self.links)
        let web = links.filter { ["https", "http"].contains($0.scheme?.lowercased()) && $0.host()?.isEmpty == false }
        mail = links.first { link in MailtoURL(link).map { !$0.to.isEmpty } ?? false }
        let secure = web.first { $0.scheme?.lowercased() == "https" }
        self.web = secure ?? web.first
        guard self.web != nil || mail != nil else { return nil }
        listID = headers["List-Id"].first.flatMap(Self.identifier)

        let posts = headers["List-Unsubscribe-Post"]
        let isOffered = posts.count == 1 && posts[0].filter { !$0.isWhitespace }.lowercased() == "list-unsubscribe=one-click"
        oneClick = isOffered && secure.map(Self.isPublic) == true ? SignatureCheck.oneClick(headers) : .unavailable
    }

    // MARK: - Parsing

    /// Links in angle brackets, in the order of the sender's preference. By RFC 2369: whitespace inside the brackets
    /// means nothing, what follows a link up to the comma is ignored, and so is everything from the first item that is
    /// not in brackets.
    static func links(_ value: String) -> [URL] {
        var rest = MessageHeaders.withoutComments(value)[...]
        var found: [URL] = []
        while true {
            rest = rest.drop(while: \.isWhitespace)
            guard rest.first == "<", let close = rest.firstIndex(of: ">") else { return found }
            let text = rest[rest.index(after: rest.startIndex)..<close].filter { !$0.isWhitespace }
            if let url = URL(string: text), url.scheme != nil { found.append(url) }
            guard let comma = rest[close...].firstIndex(of: ",") else { return found }
            rest = rest[rest.index(after: comma)...]
        }
    }

    static func identifier(_ value: String) -> String? {
        let text = MessageHeaders.withoutComments(value)
        let id: Substring
        if let open = text.lastIndex(of: "<"), let close = text[open...].firstIndex(of: ">") {
            id = text[text.index(after: open)..<close]
        } else {
            id = text[...]
        }
        let clean = id.filter { !$0.isWhitespace }.lowercased()
        return clean.isEmpty ? nil : clean
    }

    /// The request goes out without anybody seeing the address, so it must not reach the user's own network.
    static func isPublic(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased(), host.contains("."), !host.contains(":"), url.user() == nil else { return false }
        let last = host.split(separator: ".").last ?? ""
        // The last label of an IP address is a number, no domain has such.
        return !["local", "localhost", "internal", "lan", "home", "arpa"].contains(String(last)) && last.contains { !$0.isNumber } && !last.hasPrefix("0x")
    }
}

/// Whether the DKIM signature covers the unsubscribe headers and is valid, as far as a mail client can tell.
///
/// The client does not check the signature itself: the receiving server has, and wrote the result into
/// `Authentication-Results` (RFC 8601). A sender can write such a field too, so only the one of the receiving server
/// counts: the topmost, if its server name belongs to the server named in the topmost `Received`.
enum SignatureCheck {
    static func oneClick(_ headers: MessageHeaders) -> ListUnsubscribe.OneClick {
        let covering = headers["DKIM-Signature"].map(tags).filter { signature in
            let names = Set((signature["h"] ?? "").lowercased().split(separator: ":").map(String.init))
            return names.isSuperset(of: ["list-unsubscribe", "list-unsubscribe-post"])
        }.compactMap { $0["d"]?.lowercased() }
        guard !covering.isEmpty else { return .unavailable }
        guard let results = trustedResults(headers) else { return .unverified }
        let isValid = results.contains { result in
            guard result["dkim"] == "pass" else { return false }
            guard let domain = result["header.d"] ?? result["header.i"]?.split(separator: "@").last.map(String.init) else { return true }
            return covering.contains { domain == $0 || domain.hasSuffix("." + $0) }
        }
        return isValid ? .verified : .unavailable
    }

    /// "a=rsa-sha256; h=From:To" → tags without whitespace.
    private static func tags(_ value: String) -> [String: String] {
        var result: [String: String] = [:]
        for item in value.split(separator: ";") {
            guard let equals = item.firstIndex(of: "=") else { continue }
            result[item[..<equals].filter { !$0.isWhitespace }.lowercased()] = item[item.index(after: equals)...].filter { !$0.isWhitespace }
        }
        return result
    }

    /// The results of the receiving server, one dictionary per check ("dkim": "pass", "header.d": …); nil if it wrote none
    /// or that cannot be told.
    private static func trustedResults(_ headers: MessageHeaders) -> [[String: String]]? {
        func isResults(_ field: MessageHeaders.Field) -> Bool { field.name.caseInsensitiveCompare("Authentication-Results") == .orderedSame }
        func isReceived(_ field: MessageHeaders.Field) -> Bool { field.name.caseInsensitiveCompare("Received") == .orderedSame }
        guard let start = headers.fields.firstIndex(where: isResults),
              let server = headers.fields.lazy.filter(isReceived).compactMap({ receiver($0.value) }).first else { return nil }
        // One server may write several fields, but not below a mark of the server before it.
        let own = headers.fields[start...].prefix { !isReceived($0) }.filter(isResults).map { parse($0.value) }
        guard let name = own.first?.server, isSameSite(name, server) else { return nil }
        return own.filter { $0.server == name }.flatMap(\.checks)
    }

    /// The name after "by", if it is a name: inside a big service the hops are IP addresses.
    static func receiver(_ received: String) -> String? {
        let words = MessageHeaders.withoutComments(received).lowercased().split { $0.isWhitespace || $0 == ";" }
        guard let by = words.firstIndex(of: "by"), by + 1 < words.count else { return nil }
        let name = words[by + 1]
        guard name.contains("."), !name.contains(":"), name.split(separator: ".").last?.contains(where: \.isLetter) == true else { return nil }
        return String(name)
    }

    private static func parse(_ value: String) -> (server: String, checks: [[String: String]]) {
        let parts = MessageHeaders.withoutComments(value).lowercased().split(separator: ";", omittingEmptySubsequences: false)
        // After the name there may be a version. A field that starts with a result has no name.
        let server = parts.first?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return (server.contains("=") ? "" : server, parts.dropFirst().map { part in
            var check: [String: String] = [:]
            for word in part.split(whereSeparator: \.isWhitespace) {
                guard let equals = word.firstIndex(of: "=") else { continue }
                let name = String(word[..<equals])
                if check[name] == nil { check[name] = word[word.index(after: equals)...].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            }
            return check
        })
    }

    /// "mx.google.com" and "mail-x.google.com" are one site; two names under "co.uk" are not.
    static func isSameSite(_ first: String, _ second: String) -> Bool {
        if first.isEmpty || second.isEmpty { return false }
        if first == second || first.hasSuffix("." + second) || second.hasSuffix("." + first) { return first.contains(".") && second.contains(".") }
        func site(_ name: String) -> ArraySlice<Substring> {
            let labels = name.split(separator: ".")
            return labels.suffix(labels.count > 2 && labels[labels.count - 2].count <= 3 ? 3 : 2)
        }
        return site(first).count > 1 && site(first) == site(second)
    }
}
