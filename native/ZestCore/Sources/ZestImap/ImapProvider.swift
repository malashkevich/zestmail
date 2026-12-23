import Foundation

/// A mail provider whose servers are known in advance.
struct ImapProvider: Sendable {
    struct Server: Sendable, Equatable {
        var host: String, port: Int, security: ImapSecurity
        init(_ host: String, _ port: Int, _ security: ImapSecurity) { self.host = host; self.port = port; self.security = security }
    }

    /// What the provider wants instead of the ordinary password.
    enum Passwords: Sendable, Equatable {
        case ordinary
        /// A separate password for the app, created on this page.
        case app(String)
        case none
    }

    var name: String
    /// What the addresses end with, separated by spaces. "yahoo.*" also covers the national domains: "yahoo.fr",
    /// "yahoo.co.uk".
    var addresses: String
    /// What the names of its MX servers end with: they also receive mail for other domains.
    var exchangers = ""
    var imap: Server
    var smtp: Server
    var passwords = Passwords.ordinary
    var note: String?

    var acceptsPasswords: Bool { passwords != .none }

    var hint: ImapProviderHint {
        var page: URL?
        if case .app(let address) = passwords { page = URL(string: address) }
        return ImapProviderHint(name: name, appPasswordURL: page, acceptsPasswords: acceptsPasswords, note: note)
    }

    var settings: ImapServerSettings {
        ImapServerSettings(imapHost: imap.host, imapPort: imap.port, imapSecurity: imap.security,
                           smtpHost: smtp.host, smtpPort: smtp.port, smtpSecurity: smtp.security)
    }

    static func byDomain(_ domain: String) -> ImapProvider? {
        let domain = domain.lowercased()
        return all.first { $0.addresses.split(separator: " ").contains { matches(domain, $0) } }
    }

    private static func matches(_ domain: String, _ pattern: Substring) -> Bool {
        guard pattern.hasSuffix(".*") else { return domain == pattern }
        let brand = pattern.dropLast()
        guard domain.hasPrefix(brand) else { return false }
        // "com", "fr", "co.uk", but not "yahoo.example.com"
        let ending = domain.dropFirst(brand.count).split(separator: ".", omittingEmptySubsequences: false)
        return ending == ["com"] || ending.last?.count == 2 && (ending.count == 1 || ending.count == 2 && ["co", "com"].contains(ending[0]))
    }

    static func byMX(_ hosts: [String]) -> ImapProvider? {
        hosts.lazy.compactMap { host in
            let name = "." + host.lowercased()
            return all.first { $0.exchangers.split(separator: " ").contains { name.hasSuffix("." + $0) } }
        }.first
    }

    /// By either of its servers, in case the user typed them by hand: "imap.gmail.com", "smtp.mail.yahoo.com".
    static func byHost(_ host: String) -> ImapProvider? {
        let host = host.lowercased()
        if ImapProvider.isLoopback(host) { return nil }
        return all.first { provider in
            [provider.imap.host, provider.smtp.host].contains { known in
                !isLoopback(known) && MailDomain.base(known) == MailDomain.base(host)
            }
        }
    }

    static func isLoopback(_ host: String) -> Bool { ["localhost", "127.0.0.1", "::1"].contains(host.lowercased()) }

    /// Domains that only lead to a provider through their MX records don't need to be listed.
    static let all: [ImapProvider] = [
        ImapProvider(name: "Gmail", addresses: "gmail.com googlemail.com", exchangers: "google.com googlemail.com",
                     imap: .init("imap.gmail.com", 993, .tls), smtp: .init("smtp.gmail.com", 465, .tls),
                     passwords: .app("https://myaccount.google.com/apppasswords")),
        ImapProvider(name: "iCloud", addresses: "icloud.com me.com mac.com", exchangers: "icloud.com",
                     imap: .init("imap.mail.me.com", 993, .tls), smtp: .init("smtp.mail.me.com", 587, .startTLS),
                     passwords: .app("https://account.apple.com/account/manage")),
        ImapProvider(name: "Outlook", addresses: "outlook.* hotmail.* live.com msn.com", exchangers: "protection.outlook.com",
                     imap: .init("outlook.office365.com", 993, .tls), smtp: .init("smtp.office365.com", 587, .startTLS),
                     passwords: .none, note: "Microsoft lets mail apps in only through its own sign-in page, which ZestMail doesn’t support yet."),
        // Yahoo Japan is a separate company with its own servers
        ImapProvider(name: "Yahoo Japan", addresses: "yahoo.co.jp",
                     imap: .init("imap.mail.yahoo.co.jp", 993, .tls), smtp: .init("smtp.mail.yahoo.co.jp", 465, .tls)),
        ImapProvider(name: "Yahoo", addresses: "yahoo.* ymail.com rocketmail.com", exchangers: "yahoodns.net",
                     imap: .init("imap.mail.yahoo.com", 993, .tls), smtp: .init("smtp.mail.yahoo.com", 465, .tls),
                     passwords: .app("https://login.yahoo.com/account/security")),
        ImapProvider(name: "AOL", addresses: "aol.com aim.com",
                     imap: .init("imap.aol.com", 993, .tls), smtp: .init("smtp.aol.com", 465, .tls),
                     passwords: .app("https://login.aol.com/account/security")),
        ImapProvider(name: "Fastmail", addresses: "fastmail.com fastmail.fm", exchangers: "messagingengine.com",
                     imap: .init("imap.fastmail.com", 993, .tls), smtp: .init("smtp.fastmail.com", 465, .tls),
                     passwords: .app("https://app.fastmail.com/settings/security/apps")),
        ImapProvider(name: "Proton Mail", addresses: "proton.me protonmail.com pm.me", exchangers: "protonmail.ch",
                     imap: .init("127.0.0.1", 1143, .startTLS), smtp: .init("127.0.0.1", 1025, .startTLS),
                     note: "Proton encrypts mail, so other apps read it through Proton Mail Bridge. Start Bridge on this Mac and copy the password from it."),
        ImapProvider(name: "Yandex", addresses: "yandex.* ya.ru", exchangers: "yandex.net yandex.ru",
                     imap: .init("imap.yandex.com", 993, .tls), smtp: .init("smtp.yandex.com", 465, .tls),
                     passwords: .app("https://id.yandex.com/security/app-passwords")),
        ImapProvider(name: "Mail.ru", addresses: "mail.ru inbox.ru list.ru bk.ru", exchangers: "mail.ru",
                     imap: .init("imap.mail.ru", 993, .tls), smtp: .init("smtp.mail.ru", 465, .tls),
                     note: "Mail.ru wants a password for external apps. Create one in the security settings of your account."),
        // German, Austrian and Swiss mailboxes are kept apart from the rest
        ImapProvider(name: "GMX", addresses: "gmx.net gmx.de gmx.at gmx.ch", exchangers: "gmx.net",
                     imap: .init("imap.gmx.net", 993, .tls), smtp: .init("mail.gmx.net", 587, .startTLS)),
        ImapProvider(name: "GMX", addresses: "gmx.*", exchangers: "gmx.com",
                     imap: .init("imap.gmx.com", 993, .tls), smtp: .init("mail.gmx.com", 587, .startTLS)),
        ImapProvider(name: "mail.com", addresses: "mail.com", exchangers: "mail.com",
                     imap: .init("imap.mail.com", 993, .tls), smtp: .init("smtp.mail.com", 587, .startTLS)),
        ImapProvider(name: "Zoho", addresses: "zoho.com zohomail.com", exchangers: "zoho.com",
                     imap: .init("imap.zoho.com", 993, .tls), smtp: .init("smtp.zoho.com", 465, .tls)),
    ]
}

enum MailDomain {
    /// Labels under which countries register names: "example.co.uk", "example.com.au".
    private static let registries: Set<String> = ["ac", "co", "com", "edu", "gov", "net", "org"]

    /// The name somebody registered: "example.co.uk" for "mx1.example.co.uk". The whole public suffix list would be
    /// more exact, but mail servers rarely live under its exotic part.
    static func base(_ host: String) -> String {
        var labels = host.lowercased().split(separator: ".")[...]
        while labels.count > 2 {
            let isRegistry = labels.count == 3 && labels.last?.count == 2 && registries.contains(String(labels[labels.endIndex - 2]))
            if isRegistry { break }
            labels.removeFirst()
        }
        return labels.joined(separator: ".")
    }

    /// The domain of an address, or nil if it could not be put into a URL or a DNS query.
    static func of(_ email: String) -> String? {
        guard let at = email.lastIndex(of: "@"), at != email.startIndex else { return nil }
        let domain = email[email.index(after: at)...].lowercased()
        guard !domain.contains(where: { $0.isWhitespace || "/\\:?#%[]".contains($0) }) else { return nil }
        // International domains: URL turns them into their ASCII form
        guard let host = URL(string: "https://\(domain)/")?.host(percentEncoded: false)?.lowercased(),
              host.contains("."), host.count <= 253, !host.hasPrefix("."), !host.hasSuffix("."), !host.contains(".."),
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }),
              // An IP address is not a mail domain
              host.contains(where: \.isLetter) else { return nil }
        return host
    }
}
