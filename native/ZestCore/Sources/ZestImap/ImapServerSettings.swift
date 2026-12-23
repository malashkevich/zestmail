import Foundation

// The module's public contract. The signatures are agreed with the app; don't change them without need.

/// How a connection to a mail server is encrypted. There is no plain-text option on purpose.
public enum ImapSecurity: String, Sendable, Codable, CaseIterable {
    /// SSL/TLS from the first byte (993, 465).
    case tls
    /// The connection starts in the clear and must switch to TLS before the password (143, 587).
    case startTLS

    /// The usual security for a port.
    public static func usual(forPort port: Int) -> ImapSecurity { [993, 995, 465].contains(port) ? .tls : .startTLS }
}

/// Where a mailbox lives. The password is not here, it is stored separately in the same Keychain item.
public struct ImapServerSettings: Sendable, Codable, Equatable {
    public var imapHost: String
    public var imapPort: Int
    public var imapSecurity: ImapSecurity
    public var smtpHost: String
    public var smtpPort: Int
    public var smtpSecurity: ImapSecurity
    /// The login for both servers. nil means the email address.
    public var username: String?
    /// The owner's name.
    public var displayName: String?

    public init(imapHost: String, imapPort: Int = 993, imapSecurity: ImapSecurity = .tls,
                smtpHost: String, smtpPort: Int = 465, smtpSecurity: ImapSecurity = .tls,
                username: String? = nil, displayName: String? = nil) {
        self.imapHost = imapHost; self.imapPort = imapPort; self.imapSecurity = imapSecurity
        self.smtpHost = smtpHost; self.smtpPort = smtpPort; self.smtpSecurity = smtpSecurity
        self.username = username; self.displayName = displayName
    }

    /// What is known about the provider behind these servers: what to tell the user before they type a password.
    public var hint: ImapProviderHint? {
        // Proton's servers are a program on this computer, so its address says nothing, but the port does
        if ImapProvider.isLoopback(imapHost), imapPort == 1143 { return ImapProvider.byDomain("proton.me")?.hint }
        return ImapProvider.byHost(imapHost)?.hint
    }
}

public struct ImapProviderHint: Sendable, Equatable {
    /// "iCloud", "Yahoo"…
    public var name: String
    /// The page where an app password is created; the ordinary password does not work there.
    public var appPasswordURL: URL?
    /// The provider accepts no passwords at all, so this kind of mailbox cannot connect.
    public var acceptsPasswords: Bool
    /// Something else worth knowing.
    public var note: String?
}

/// Everything needed to open the mailbox.
struct ImapCredentials: Sendable, Equatable {
    enum Secret: Sendable, Equatable {
        case password(String)
        /// OAuth: the transport is ready for it, no sign-in uses it yet.
        case accessToken(String)
    }

    var email: String
    var secret: Secret
    var settings: ImapServerSettings

    var username: String { settings.username.flatMap { $0.isEmpty ? nil : $0 } ?? email }
}

extension ImapServerSettings {
    /// Gmail's servers behave differently: SMTP puts the copy in Sent itself and "All Mail" is the archive.
    var isGmail: Bool { Self.isGmail(imapHost) || Self.isGmail(smtpHost) }

    private static func isGmail(_ host: String) -> Bool {
        let host = host.lowercased()
        return ["gmail.com", "googlemail.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
