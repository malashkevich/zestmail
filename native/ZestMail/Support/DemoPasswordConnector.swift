import Foundation
import ZestCore
import ZestImap

/// The demo of a mailbox that opens with a password (`-fake`): nothing leaves the Mac. Any address and any password
/// work except the ones below, which show what can go wrong.
actor DemoPasswordConnector: PasswordSignInConnector {
    nonisolated let kind = "fake-imap"
    /// One demo mailbox, whatever the address: folders, and no way to find out whether a message was sent.
    nonisolated let backend: FakeBackend

    /// Its servers are found.
    static let email = "alex@studio.example"
    /// This password is rejected.
    static let wrongPassword = "wrong"
    /// Addresses of this domain have no known servers.
    static let unknownDomain = "unknown.example"

    /// The servers of the connected mailboxes by lowercased address.
    private var connected: [String: ImapServerSettings] = [:]

    init() {
        backend = FakeBackend(mode: .folders, dataset: Self.dataset(), delay: .milliseconds(150))
    }

    func restore() async -> [ConnectedAccount] { [] }
    func signOut(email: String) async { connected[email.lowercased()] = nil }
    func savedSettings(email: String) async -> ImapServerSettings? { connected[email.lowercased()] }

    func discover(email: String) async -> ImapServerSettings? {
        guard (try? await Task.sleep(for: .milliseconds(600))) != nil else { return nil }
        let domain = email.lowercased().split(separator: "@").last.map(String.init) ?? ""
        switch domain {
        case Self.unknownDomain: return nil
        // Real names: the hint about the provider comes from them.
        case "icloud.com":
            return ImapServerSettings(imapHost: "imap.mail.me.com", smtpHost: "smtp.mail.me.com", smtpPort: 587, smtpSecurity: .startTLS)
        case "outlook.com":
            return ImapServerSettings(imapHost: "outlook.office365.com", smtpHost: "smtp.office365.com", smtpPort: 587, smtpSecurity: .startTLS)
        default: return ImapServerSettings(imapHost: "imap.\(domain)", smtpHost: "smtp.\(domain)")
        }
    }

    func signIn(email: String, password: String, settings: ImapServerSettings) async throws -> ConnectedAccount {
        try await Task.sleep(for: .seconds(1))
        if let hint = settings.hint {
            guard hint.acceptsPasswords else { throw ImapSignInError.passwordsNotAccepted(provider: hint.name) }
            if let url = hint.appPasswordURL { throw ImapSignInError.appPasswordRequired(host: settings.imapHost, provider: hint.name, url: url) }
        }
        if password == Self.wrongPassword { throw ImapSignInError.wrongPassword(host: settings.imapHost) }
        // There is one mailbox behind all addresses, so there is no second one.
        if let other = connected.keys.first, other != email.lowercased() {
            throw ImapSignInError.refused(host: settings.imapHost, reply: "The demo has one mailbox of this kind, \(other).")
        }
        connected[email.lowercased()] = settings
        return ConnectedAccount(kind: kind, email: email, backend: backend)
    }

    private static func dataset(now: Date = Date()) -> FakeDataset {
        let me = EmailAddress(name: "Alex Morgan", email: email)
        let ruth = EmailAddress(name: "Ruth Adler", email: "ruth@adler-print.example")
        let host = EmailAddress(name: "Studio Hosting", email: "billing@hosting.example")
        let tom = EmailAddress(name: "Tom Lindqvist", email: "tom@lindqvist.example")
        let rows: [(EmailAddress, String, String, Bool, FakeLocation)] = [
            (ruth, "Proofs for the poster", "Hi Alex,\n\nThe proofs are back from the press. The blue came out a little darker than on screen.\n\nRuth", false, .role(.inbox)),
            (tom, "Workshop on Saturday", "We start at ten. Bring the big rulers if you can.", false, .role(.inbox)),
            (host, "Your invoice for December", "Invoice 5521, total 12.00. No action is needed.", true, .role(.inbox)),
            (ruth, "Paper samples", "I put three sheets in the post for you: two uncoated, one with a light texture.", true, .role(.inbox)),
            (me, "Re: Paper samples", "They arrived, thank you. The textured one is perfect.", true, .role(.sent)),
            (tom, "Workshop plan", "Two hours of drawing, lunch, then printing.", true, .user("Workshops")),
            (host, "Maintenance on Sunday night", "Mail may be delayed for a few minutes.", true, .role(.archive)),
        ]
        let messages = rows.enumerated().map { index, row in
            // Keys do not overlap with the other demo mailboxes: Message-IDs are built from them.
            FakeMessage(key: 2001 + index, from: row.0, to: [row.0 == me ? ruth : me], subject: row.1, text: row.2,
                        date: now.addingTimeInterval(-3600 * Double(index * 7 + 1)), isRead: row.3, location: row.4)
        }
        return FakeDataset(owner: me, userMailboxes: ["Workshops"], messages: messages)
    }
}
