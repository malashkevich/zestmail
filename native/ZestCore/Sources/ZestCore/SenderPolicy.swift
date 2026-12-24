import Foundation

// What the owner has decided about senders, and the rules that follow from it. Pure logic: `Store` keeps the decisions and
// applies them to arriving mail.

/// Whom a decision is about: one address, or a domain with everything under it. Lowercase.
public struct SenderKey: Hashable, Sendable, Codable, RawRepresentable, Comparable {
    /// "ann@example.com" or "@example.com".
    public let rawValue: String

    public init?(rawValue: String) {
        let text = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let at = text.lastIndex(of: "@"), text.index(after: at) != text.endIndex else { return nil }
        self.rawValue = text
    }

    /// nil if this is not an address.
    public init?(address: String) {
        self.init(rawValue: address)
        if isDomain { return nil }
    }

    /// The domain of an address. nil if this is not an address.
    public init?(domainOf address: String) {
        guard let key = SenderKey(address: address) else { return nil }
        self.init(rawValue: "@" + key.domain)
    }

    public var isDomain: Bool { rawValue.hasPrefix("@") }
    /// Without "@".
    public var domain: String { rawValue.lastIndex(of: "@").map { String(rawValue[rawValue.index(after: $0)...]) } ?? "" }
    /// For display.
    public var title: String { isDomain ? domain : rawValue }

    /// Every key that covers the address, the most particular first: the address, its domain, the domains above it.
    public static func covering(_ address: String) -> [SenderKey] {
        guard let key = SenderKey(address: address) else { return [] }
        var labels = key.domain.split(separator: ".")
        var keys = [key]
        while labels.count > 1 || keys.count == 1, !labels.isEmpty {
            if let domain = SenderKey(rawValue: "@" + labels.joined(separator: ".")) { keys.append(domain) }
            labels.removeFirst()
        }
        return keys
    }

    public func covers(_ address: String) -> Bool { Self.covering(address).contains(self) }

    /// Anybody can have an address there, so a decision about the whole domain makes no sense.
    public var isPublicDomain: Bool { Self.publicDomains.contains(domain) }

    private static let publicDomains: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "hotmail.co.uk", "hotmail.fr", "live.com", "msn.com",
        "yahoo.com", "yahoo.co.uk", "yahoo.co.jp", "yahoo.fr", "yahoo.de", "ymail.com", "rocketmail.com", "aol.com",
        "icloud.com", "me.com", "mac.com", "proton.me", "protonmail.com", "pm.me", "tutanota.com", "tuta.com",
        "gmx.com", "gmx.de", "gmx.net", "gmx.at", "web.de", "t-online.de", "freenet.de", "mail.com", "zoho.com",
        "fastmail.com", "fastmail.fm", "hey.com", "duck.com", "mail.ru", "bk.ru", "inbox.ru", "list.ru", "internet.ru",
        "yandex.ru", "yandex.com", "ya.ru", "rambler.ru", "ukr.net", "i.ua", "meta.ua", "orange.fr", "free.fr", "laposte.net",
        "wanadoo.fr", "sfr.fr", "libero.it", "virgilio.it", "wp.pl", "o2.pl", "onet.pl", "interia.pl", "seznam.cz",
        "qq.com", "163.com", "126.com", "sina.com", "naver.com", "daum.net", "hanmail.net", "comcast.net", "verizon.net",
        "att.net", "btinternet.com", "uol.com.br", "bol.com.br", "terra.com.br", "rediffmail.com",
    ]

    public static func < (a: SenderKey, b: SenderKey) -> Bool { a.rawValue < b.rawValue }
}

/// Whether mail from a sender may come in.
public enum SenderDecision: String, Sendable, Codable, CaseIterable {
    case allowed, blocked
}

/// Notifications about mail from a sender, whatever the general setting is.
public enum SenderNotification: String, Sendable, Codable, CaseIterable {
    case always, never
}

/// The most particular decision wins: an allowed address of a blocked domain is allowed.
public struct SenderDecisions<Value: Sendable & Hashable>: Sendable, Hashable {
    public var values: [SenderKey: Value]
    public init(_ values: [SenderKey: Value] = [:]) { self.values = values }

    public func callAsFunction(_ address: String) -> (key: SenderKey, value: Value)? {
        guard !values.isEmpty else { return nil }
        for key in SenderKey.covering(address) { if let value = values[key] { return (key, value) } }
        return nil
    }
}

/// Which senders wait in the Screener. Everybody the owner knows in any way passes. Addresses are in lowercase.
public struct ScreeningRules: Sendable {
    /// Only mail that came later is screened: turning the Screener on must not empty Inbox.
    public var since: Date
    /// Every address the owner writes from.
    public var own: Set<String>
    /// Those whose mail was already here when the Screener was turned on.
    public var known: Set<String>
    public var writtenTo: Set<String>
    public var contacts: Set<String>
    public var vips: Set<String>
    public var decisions: SenderDecisions<SenderDecision>

    public init(since: Date, own: Set<String> = [], known: Set<String> = [], writtenTo: Set<String> = [], contacts: Set<String> = [],
                vips: Set<String> = [], decisions: SenderDecisions<SenderDecision> = .init()) {
        self.since = since; self.own = own; self.known = known; self.writtenTo = writtenTo; self.contacts = contacts
        self.vips = vips; self.decisions = decisions
    }

    /// Mailing lists are like everybody else: `sender` is the address in From. A message without one cannot be decided about,
    /// so it is let through. So is a blocked sender: their mail is moved, not held.
    public func holds(_ sender: String, date: Date) -> Bool {
        let sender = sender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard date >= since, SenderKey(address: sender) != nil else { return false }
        if own.contains(sender) || known.contains(sender) || writtenTo.contains(sender) || contacts.contains(sender) || vips.contains(sender) {
            return false
        }
        return decisions(sender) == nil
    }
}

/// When a new message brings a muted conversation back: it is addressed to the owner and to nobody else.
public enum MuteRule {
    /// - Parameter own: every address the owner writes from, in lowercase.
    public static func wakes(from: [EmailAddress], to: [EmailAddress], cc: [EmailAddress], own: Set<String>) -> Bool {
        func isOwn(_ address: EmailAddress) -> Bool { own.contains(address.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
        return !from.contains(where: isOwn) && cc.isEmpty && !to.isEmpty && to.allSatisfy(isOwn)
    }
}
