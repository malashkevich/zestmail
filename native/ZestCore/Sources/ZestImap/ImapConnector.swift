import Foundation
import ZestAuth
import ZestCore

// The module's public contract. The signatures are agreed with the app; don't change them without need.

/// Mailboxes that open with a password: finding the servers, checking the password, storing it in Keychain and
/// creating `ImapBackend`. Any number of mailboxes.
public final class ImapConnector: AccountConnector {
    public let kind = "imap"

    let store: any ImapCredentialStore
    let transport: any ImapTransport
    let discovery: ImapDiscovery
    let timing: ImapTiming
    private let attempts = SignInAttempts()

    public convenience init() {
        self.init(store: KeychainImapCredentialStore(), transport: SwiftMailTransport(), network: SystemDiscoveryNetwork())
    }

    init(store: any ImapCredentialStore, transport: any ImapTransport, network: any DiscoveryNetwork, timing: ImapTiming = ImapTiming()) {
        self.store = store; self.transport = transport; self.timing = timing
        discovery = ImapDiscovery(network: network)
    }

    public func restore() async -> [ConnectedAccount] {
        var mailboxes: [StoredMailbox] = []
        do {
            for email in try store.emails().sorted() {
                do {
                    if let mailbox = try store.load(email: email) { mailboxes.append(mailbox) }
                } catch {
                    // Usually the user declined the Keychain request. The other mailboxes must still open
                    ImapLog.failure("restore: can't read a saved mailbox, \(ImapLog.name(error))")
                }
            }
        } catch {
            ImapLog.failure("restore: can't list saved mailboxes, \(ImapLog.name(error))")
        }
        ImapLog.event("restore: saved mailboxes found: \(mailboxes.count)")
        return mailboxes.map(account)
    }

    public func signOut(email: String) async {
        do {
            try store.delete(email: email)
            ImapLog.event("sign-out: saved mailbox deleted")
        } catch {
            ImapLog.failure("sign-out: mailbox not deleted, \(ImapLog.name(error))")
        }
    }

    /// Finds the servers for the address. nil: not found, the user has to enter them. Sends no password anywhere;
    /// the domain's own server learns the address, others only the domain.
    public func discover(email: String) async -> ImapServerSettings? {
        let found = await discovery.settings(for: email)
        ImapLog.event("discover: \(found == nil ? "nothing found" : "found")")
        return found
    }

    /// The servers a connected mailbox was signed in to with, for signing in to it again. Never the password. nil: there
    /// is no such mailbox, or Keychain did not let it be read. Does not touch the network.
    public func savedSettings(email: String) async -> ImapServerSettings? {
        do {
            return try store.load(email: email)?.settings
        } catch {
            ImapLog.failure("saved settings: can't read, \(ImapLog.name(error))")
            return nil
        }
    }

    /// Checks that both servers accept the password and saves the mailbox. Signing in to an already connected address
    /// replaces its password and settings. Throws `ImapSignInError`, a Keychain error or `CancellationError`.
    /// A cancelled sign-in, or one that a later sign-in superseded, leaves no saved credentials.
    public func signIn(email: String, password: String, settings: ImapServerSettings) async throws -> ConnectedAccount {
        let attempt = attempts.begin()
        do {
            let mailbox = try Self.checked(email: email, password: password, settings: settings)
            try await verify(mailbox)
            try save(mailbox, attempt)
            ImapLog.event("sign-in: done")
            return account(mailbox)
        } catch {
            ImapLog.failure("sign-in failed: \(Self.logReason(error))")
            throw error
        }
    }

    private func save(_ mailbox: StoredMailbox, _ attempt: Int) throws {
        let previous = try? store.load(email: mailbox.email)
        try attempts.commit(attempt, save: { try store.save(mailbox) }, undo: {
            do {
                if let previous { try store.save(previous) } else { try store.delete(email: mailbox.email) }
            } catch {
                ImapLog.failure("sign-in: mailbox of a cancelled attempt not deleted, \(ImapLog.name(error))")
            }
        })
    }

    private static func logReason(_ error: any Error) -> String {
        guard let error = error as? ImapSignInError else { return ImapLog.name(error) }
        // Only the name of the case: a server's reply can quote the address
        return Mirror(reflecting: error).children.first?.label ?? String(describing: error)
    }

    private func account(_ mailbox: StoredMailbox) -> ConnectedAccount {
        ConnectedAccount(kind: kind, email: mailbox.email,
                         backend: ImapBackend(credentials: mailbox.credentials, transport: transport, timing: timing))
    }

    /// Everything here ends up in protocol commands, so control characters are refused.
    private static func checked(email: String, password: String, settings: ImapServerSettings) throws -> StoredMailbox {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EmailAddress(email: email).isValid else { throw ImapSignInError.invalidInput("Enter a full email address.") }
        guard !password.isEmpty else { throw ImapSignInError.invalidInput("Enter the password.") }
        var settings = settings
        settings.imapHost = settings.imapHost.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.smtpHost = settings.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.username = settings.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        func isClean(_ text: String) -> Bool { !text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F } }
        for host in [settings.imapHost, settings.smtpHost] {
            guard !host.isEmpty, isClean(host), !host.contains(where: { $0.isWhitespace || "/@".contains($0) }) else {
                throw ImapSignInError.invalidInput("Enter the names of the incoming and outgoing servers.")
            }
        }
        guard [settings.imapPort, settings.smtpPort].allSatisfy((1...65535).contains) else {
            throw ImapSignInError.invalidInput("A port is a number from 1 to 65535.")
        }
        guard isClean(password), isClean(settings.username ?? "") else {
            throw ImapSignInError.invalidInput("The user name or password contains characters that can’t be used.")
        }
        // Google shows app passwords in groups of four with spaces
        let compact = password.filter { !$0.isWhitespace }
        let isGoogleAppPassword = settings.isGmail && compact.count == 16 && compact.allSatisfy { $0.isASCII && $0.isLetter }
        return StoredMailbox(email: email, password: isGoogleAppPassword ? compact : password, settings: settings)
    }

    /// One after the other: with a wrong password one refusal is enough.
    private func verify(_ mailbox: StoredMailbox) async throws {
        let settings = mailbox.settings
        // Knowingly useless attempts could lock the mailbox
        if let provider = ImapProvider.byHost(settings.imapHost), !provider.acceptsPasswords {
            throw ImapSignInError.passwordsNotAccepted(provider: provider.name)
        }
        let opener = ImapOpener(credentials: mailbox.credentials, transport: transport, timing: timing)
        try await Self.explaining(settings.imapHost, settings.imapPort) { await (try opener.mailbox()).close() }
        try await Self.explaining(settings.smtpHost, settings.smtpPort) { await (try opener.submission()).close() }
    }

    private static func explaining(_ host: String, _ port: Int, _ body: () async throws -> Void) async throws {
        do { try await body() } catch let failure as ImapFailure {
            throw ImapSignInError(failure, host: host, port: port)
        }
    }
}
