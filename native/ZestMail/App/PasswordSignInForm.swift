import Foundation
import Observation
import ZestCore
import ZestImap

/// What the user types to connect a mailbox with a password, and the search for its servers.
///
/// The password is only here and in the request: the form goes away together with the attempt to add the mailbox.
@Observable @MainActor
final class PasswordSignInForm {
    enum Lookup: Equatable {
        /// The address is not finished yet.
        case idle
        case searching
        case found
        /// The user has to enter the servers.
        case notFound
    }

    var email: String { didSet { if email != oldValue { emailChanged() } } }
    var password = ""
    /// The servers as they are typed.
    var servers = ServerFields() { didSet { if servers != oldValue, !isFilling { isEdited = true } } }
    var showsServers = false
    private(set) var lookup = Lookup.idle
    /// What is wrong with the address.
    private(set) var emailProblem: String?
    /// The mailbox is here already, only its password is needed.
    let isAgain: Bool

    private let connector: any PasswordSignInConnector
    /// The address the current servers were looked up for.
    @ObservationIgnored private var lookedUp: String?
    /// Its domain. Unlike the address, it is remembered while the address is being changed.
    @ObservationIgnored private var domain = ""
    /// The user has changed the servers.
    @ObservationIgnored private var isEdited = false
    @ObservationIgnored private var isFilling = false
    @ObservationIgnored private var task: Task<Void, Never>?

    init(connector: any PasswordSignInConnector, signingInAgainTo email: String?) {
        self.connector = connector
        self.email = email ?? ""
        isAgain = email != nil
        if isAgain { lookUp() }
    }

    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isComplete: Bool { EmailAddress(email: address).isValid }

    /// What is known about the provider behind the servers.
    var hint: ImapProviderHint? { isSettled ? servers.settings(for: address).hint : nil }
    /// The search is over, one way or the other.
    var isSettled: Bool { lookup == .found || lookup == .notFound }
    var acceptsPasswords: Bool { hint?.acceptsPasswords ?? true }
    var canSignIn: Bool { isSettled && acceptsPasswords && isComplete && !password.isEmpty && servers.isFilled }
    /// "imap.example.com · smtp.example.com"
    var summary: String { "\(servers.imapHost) · \(servers.smtpHost)" }

    /// The user left the address field. An unfinished address is not an error yet.
    func emailEntered() {
        if isComplete { lookUp() }
    }

    /// The user wants to go on.
    func proceed() {
        if isComplete { lookUp() } else { emailProblem = "Enter a full email address." }
    }

    func cancelLookup() {
        task?.cancel()
        task = nil
    }

    func signIn() async throws -> ConnectedAccount {
        do {
            return try await connector.signIn(email: address, password: password, settings: servers.settings(for: address))
        } catch let error as ImapSignInError {
            if error.isAboutServers { showsServers = true }
            throw error
        }
    }

    private func emailChanged() {
        emailProblem = nil
        guard address.lowercased() != lookedUp else { return }
        cancelLookup()
        lookedUp = nil
        lookup = .idle
    }

    private func lookUp() {
        let address = self.address.lowercased()
        guard lookedUp != address else { return }
        let isSameDomain = domain == Self.domain(of: address)
        lookedUp = address
        domain = Self.domain(of: address)
        cancelLookup()
        // The user has already set up the servers of this domain and corrects only the name.
        if isEdited, isSameDomain {
            lookup = .found
            return
        }
        lookup = .searching
        task = Task { [connector, isAgain] in
            var found = isAgain ? await connector.savedSettings(email: address) : nil
            if found == nil, !Task.isCancelled { found = await connector.discover(email: address) }
            guard !Task.isCancelled else { return }
            finish(found)
        }
    }

    private func finish(_ found: ImapServerSettings?) {
        // Without an answer, servers typed by hand stay; those found for another address say nothing about this one.
        if found != nil || !isEdited {
            isFilling = true
            servers = ServerFields(found)
            isFilling = false
            isEdited = false
        }
        showsServers = found == nil
        lookup = found == nil ? .notFound : .found
        // It would go nowhere, so don't keep it.
        if !acceptsPasswords { password = "" }
    }

    private static func domain(of address: String) -> String {
        address.split(separator: "@").last.map(String.init) ?? ""
    }
}

/// `ImapServerSettings` as text fields.
struct ServerFields: Equatable {
    var imapHost = "", imapPort = "993", imapSecurity = ImapSecurity.tls
    var smtpHost = "", smtpPort = "465", smtpSecurity = ImapSecurity.tls
    /// Empty: the same as the address.
    var username = ""
    private var displayName: String?

    init() {}

    init(_ settings: ImapServerSettings?) {
        guard let settings else { return }
        imapHost = settings.imapHost; imapPort = String(settings.imapPort); imapSecurity = settings.imapSecurity
        smtpHost = settings.smtpHost; smtpPort = String(settings.smtpPort); smtpSecurity = settings.smtpSecurity
        username = settings.username ?? ""
        displayName = settings.displayName
    }

    var isFilled: Bool {
        [imapHost, smtpHost].allSatisfy { !$0.allSatisfy(\.isWhitespace) }
            && [imapPort, smtpPort].allSatisfy { Int($0).map((1...65535).contains) ?? false }
    }

    func settings(for address: String) -> ImapServerSettings {
        let login = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return ImapServerSettings(
            imapHost: imapHost.trimmingCharacters(in: .whitespacesAndNewlines), imapPort: Int(imapPort) ?? 0, imapSecurity: imapSecurity,
            smtpHost: smtpHost.trimmingCharacters(in: .whitespacesAndNewlines), smtpPort: Int(smtpPort) ?? 0, smtpSecurity: smtpSecurity,
            username: login.isEmpty || login == address ? nil : login, displayName: displayName)
    }
}

private extension ImapSignInError {
    /// Another password would not help, another server or port may.
    var isAboutServers: Bool {
        switch self {
        case .hostNotFound, .unreachable, .noAnswer, .tlsFailed, .untrustedCertificate, .notMailServer: true
        case .invalidInput, .wrongPassword, .appPasswordRequired, .passwordsNotAccepted, .connectionDropped, .busy, .refused: false
        }
    }
}
