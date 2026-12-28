import Foundation
import ZestCore

/// Your own side in the HubSpot panel: people and companies on your domains are
/// colleagues, shown after the people you're actually dealing with. A public mail domain says nothing about who
/// works where, so it never counts as yours.
///
/// The domains HubSpot is not shown for are such a set too, chosen by hand.
public struct OwnDomains: Hashable, Sendable {
    private static let publicDomains: Set<String> = [
        // International
        "aol.com", "fastmail.com", "gmail.com", "googlemail.com", "hey.com", "hotmail.com", "icloud.com", "live.com", "mac.com",
        "mail.com", "me.com", "msn.com", "outlook.com", "pm.me", "proton.me", "protonmail.com", "tuta.io", "tutanota.com",
        "yahoo.com", "ymail.com", "zoho.com",
        // National
        "163.com", "bk.ru", "gmx.com", "gmx.de", "gmx.net", "inbox.ru", "list.ru", "mail.ru", "qq.com", "rambler.ru",
        "web.de", "ya.ru", "yandex.com", "yandex.ru",
    ]

    private let domains: Set<String>

    /// The company domains of your own addresses.
    public init(emails: some Sequence<String>) {
        domains = Set(emails.compactMap(Self.domain)).subtracting(Self.publicDomains)
    }

    /// These very domains, public ones too.
    public init(domains: some Sequence<String>) {
        self.domains = Set(domains.compactMap(Self.normalized))
    }

    /// In alphabetical order.
    public var names: [String] { domains.sorted() }

    /// The domain in what the user typed: "@Alder.example", "ann@alder.example" and "https://www.alder.example/about" are all
    /// "alder.example". nil: there is none.
    public static func normalized(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = value.range(of: "://") { value.removeSubrange(..<scheme.upperBound) }
        value = String(value.prefix { !"/?#:".contains($0) })
        if let at = value.lastIndex(of: "@") { value.removeSubrange(...at) }
        if value.hasPrefix("www.") { value.removeFirst(4) }
        return EmailAddress(email: "name@" + value).isValid ? value : nil
    }

    public static func domain(of email: String?) -> String? {
        guard let email, email.contains("@") else { return nil }
        return email.split(separator: "@", omittingEmptySubsequences: false).last?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// On one of your domains, or a subdomain of one: "eu.alder.example" counts for "alder.example".
    public func contains(_ domain: String?) -> Bool {
        guard var value = domain?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty else { return false }
        if value.hasPrefix("www.") { value.removeFirst(4) }
        return domains.contains { value == $0 || value.hasSuffix("." + $0) }
    }

    /// Everyone else first, colleagues last, each in their original order.
    public func othersFirst<T>(_ items: [T], domain: (T) -> String?) -> [T] {
        items.filter { !contains(domain($0)) } + items.filter { contains(domain($0)) }
    }
}
