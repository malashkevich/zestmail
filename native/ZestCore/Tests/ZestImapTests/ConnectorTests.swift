import Foundation
import Synchronization
import Testing
import ZestCore
@testable import ZestImap

/// Answers from a table; remembers what was asked.
final class FakeNetwork: DiscoveryNetwork, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var pages: [String: String] = [:]
    var mx: [String: [String]] = [:]
    var services: [String: [ServiceRecord]] = [:]
    var open: Set<String> = []
    var privateHosts: Set<String> = []
    var asked: [String] { lock.withLock { log } }

    func text(at url: URL) async -> String? {
        lock.withLock { log.append(url.absoluteString) }
        return pages.first { url.absoluteString.hasPrefix($0.key) }?.value
    }
    func mailExchangers(of domain: String) async -> [String] { lock.withLock { log.append("MX \(domain)") }; return mx[domain] ?? [] }
    func services(_ name: String) async -> [ServiceRecord] { services[name] ?? [] }
    func accepts(host: String, port: Int) async -> Bool { open.contains("\(host):\(port)") }
    func isPrivate(host: String) async -> Bool { privateHosts.contains(host) }
}

private func config(_ host: String, username: String = "%EMAILADDRESS%", socket: String = "SSL") -> String {
    """
    <?xml version="1.0"?><clientConfig version="1.1"><emailProvider id="x"><displayName>Example &amp; Co</displayName>
    <incomingServer type="pop3"><hostname>pop.\(host)</hostname><port>995</port><socketType>SSL</socketType></incomingServer>
    <incomingServer type="imap"><hostname>plain.\(host)</hostname><port>143</port><socketType>plain</socketType></incomingServer>
    <incomingServer type="imap"><hostname>start.\(host)</hostname><port>143</port><socketType>STARTTLS</socketType></incomingServer>
    <incomingServer type="imap"><hostname>imap.\(host)</hostname><port>993</port><socketType>\(socket)</socketType><username>\(username)</username></incomingServer>
    <outgoingServer type="smtp"><hostname>smtp.\(host)</hostname><port>587</port><socketType>STARTTLS</socketType><username>\(username)</username></outgoingServer>
    </emailProvider></clientConfig>
    """
}

@Suite struct DiscoveryTests {
    private func discover(_ email: String, _ network: FakeNetwork) async -> ImapServerSettings? { await ImapDiscovery(network: network).settings(for: email) }

    @Test func knownProviderNeedsNoNetwork() async {
        let network = FakeNetwork()
        let settings = await discover(" Someone@iCloud.com ", network)
        #expect(settings == ImapServerSettings(imapHost: "imap.mail.me.com", smtpHost: "smtp.mail.me.com", smtpPort: 587, smtpSecurity: .startTLS))
        #expect(settings?.hint?.name == "iCloud" && network.asked.isEmpty)
        #expect(await discover("a@outlook.com", network)?.hint?.acceptsPasswords == false)
        #expect(await discover("a@proton.me", network)?.hint?.note?.contains("Bridge") == true)
    }

    @Test func domainsOwnAnswerComesFirst() async {
        let network = FakeNetwork()
        network.pages = ["https://autoconfig.example.com/": config("own.net", username: "%EMAILLOCALPART%"),
                         "https://autoconfig.thunderbird.net/v1.1/example.com": config("database.net")]
        #expect(await discover("joe@example.com", network) == ImapServerSettings(
            imapHost: "imap.own.net", smtpHost: "smtp.own.net", smtpPort: 587, smtpSecurity: .startTLS, username: "joe"))
        #expect(!network.asked.contains { $0.contains("thunderbird") && $0.contains("joe") }, "the database must not learn the address")
    }

    @Test func privateAddressesAreNotTrusted() async {
        let network = FakeNetwork()
        network.pages = ["https://autoconfig.example.com/": config("own.net"), "https://autoconfig.thunderbird.net/v1.1/example.com": config("database.net")]
        network.privateHosts = ["smtp.own.net"]
        #expect(await discover("joe@example.com", network)?.imapHost == "imap.database.net")
    }

    @Test func mailKeptByKnownProvider() async {
        let network = FakeNetwork()
        network.mx = ["example.com": ["aspmx.l.google.com"]]
        #expect(await discover("joe@example.com", network)?.imapHost == "imap.gmail.com")
    }

    @Test func databaseByMailServer() async {
        let network = FakeNetwork()
        network.mx = ["example.com": ["mx1.hosting.co.uk"]]
        network.pages = ["https://autoconfig.thunderbird.net/v1.1/hosting.co.uk": config("hosting.co.uk")]
        #expect(await discover("joe@example.com", network)?.imapHost == "imap.hosting.co.uk")
    }

    @Test func serviceRecords() async {
        let network = FakeNetwork()
        network.services = ["_imaps._tcp.example.com": [.init(priority: 10, weight: 1, port: 993, target: "b.example.com."),
                                                        .init(priority: 5, weight: 1, port: 993, target: "light.example.com."),
                                                        .init(priority: 5, weight: 9, port: 993, target: "heavy.example.com.")],
                            "_submissions._tcp.example.com": [.init(priority: 0, weight: 0, port: 0, target: ".")],
                            "_submission._tcp.example.com": [.init(priority: 0, weight: 0, port: 587, target: "out.example.com")]]
        #expect(await discover("joe@example.com", network) == ImapServerSettings(
            imapHost: "heavy.example.com", smtpHost: "out.example.com", smtpPort: 587, smtpSecurity: .startTLS))
    }

    @Test func usualNames() async {
        let network = FakeNetwork()
        network.open = ["mail.example.com:993", "mail.example.com:587", "smtp.example.com:587"]
        #expect(await discover("joe@example.com", network) == ImapServerSettings(
            imapHost: "mail.example.com", smtpHost: "smtp.example.com", smtpPort: 587, smtpSecurity: .startTLS))
        #expect(await discover("joe@other.com", network) == nil)
    }

    @Test func badInput() async {
        let network = FakeNetwork()
        for email in ["", "joe", "joe@", "@example.com", "joe@localhost", "joe@10.0.0.1", "joe@exa mple.com", "joe@example.com/x", "joe@a..com"] {
            #expect(await discover(email, network) == nil, "\(email)")
        }
        #expect(network.asked.isEmpty)
        #expect(Autoconfig.parse("<html>Not found</html>", email: "a@b.c") == nil)
        #expect(Autoconfig.parse(config("x.net", socket: "plain"), email: "a@b.c")?.imapHost == "start.x.net")
    }

    @Test func dnsRecords() {
        let mx = Data([0, 10, 2]) + Data("mx".utf8) + Data([3]) + Data("com".utf8) + Data([0])
        #expect(DNSRecord.mailExchanger(mx)?.host == "mx.com" && DNSRecord.mailExchanger(mx)?.preference == 10)
        #expect(DNSRecord.mailExchanger(mx.dropLast(3)) == nil)
        #expect(DNSRecord.service(Data([0, 1, 0, 2, 3, 0xE1, 1, 0x61, 0])) == ServiceRecord(priority: 1, weight: 2, port: 993, target: "a"))
        #expect(["10.1.1.1", "172.20.0.1", "192.168.1.1", "127.0.0.1", "::1", "fe80::1", "fd00::1", "::ffff:10.0.0.1"].allSatisfy(PrivateAddress.isPrivate))
        #expect(!["8.8.8.8", "172.32.0.1", "2a00:1450::1"].contains(where: PrivateAddress.isPrivate))
    }
}

@Suite struct ConnectorTests {
    private func connector(_ store: InMemoryImapCredentialStore) -> ImapConnector {
        ImapConnector(store: store, transport: SwiftMailTransport(allowsPlainText: true, commandTimeout: 3), network: FakeNetwork(), timing: Mailbox.timing())
    }

    @Test func signInRestoreSignOut() async throws {
        let mailbox = try await Mailbox(), store = InMemoryImapCredentialStore()
        let connector = connector(store)
        let account = try await connector.signIn(email: " Me@Example.com", password: "secret", settings: withUsername(mailbox.settings))
        #expect(account.kind == "imap" && account.email == "Me@Example.com")
        #expect(try await account.backend.listMailboxes().first?.role == .inbox)
        #expect(mailbox.smtp.commands.contains { $0.hasPrefix("AUTH") }, "the outgoing server is checked too")

        let connections = mailbox.imap.connectionCount
        let restored = await self.connector(store).restore()
        #expect(restored.map(\.email) == ["Me@Example.com"] && mailbox.imap.connectionCount == connections, "restoring opens no connections")
        #expect(try await restored[0].backend.listMailboxes().count == 6)

        await connector.signOut(email: "ME@example.com")
        #expect(await connector.restore().isEmpty)
    }

    private func withUsername(_ settings: ImapServerSettings) -> ImapServerSettings {
        var settings = settings
        settings.username = "me@example.com"
        return settings
    }

    @Test func severalMailboxes() async throws {
        let settings = ImapServerSettings(imapHost: "a", smtpHost: "b")
        let store = InMemoryImapCredentialStore(.init(email: "b@x.com", password: "1", settings: settings), .init(email: "a@x.com", password: "2", settings: settings))
        #expect(await connector(store).restore().map(\.email) == ["a@x.com", "b@x.com"])
        await connector(store).signOut(email: "a@x.com")
        #expect(await connector(store).restore().map(\.email) == ["b@x.com"])
    }

    @Test func savedSettingsAreForSigningInAgain() async throws {
        let mailbox = try await Mailbox(), store = InMemoryImapCredentialStore()
        let connector = connector(store), settings = withUsername(mailbox.settings)
        #expect(await connector.savedSettings(email: "me@example.com") == nil)
        _ = try await connector.signIn(email: "Me@Example.com", password: "secret", settings: settings)
        #expect(await connector.savedSettings(email: "me@example.COM") == settings)
        #expect(await connector.savedSettings(email: "other@example.com") == nil)
        await connector.signOut(email: "me@example.com")
        #expect(await connector.savedSettings(email: "me@example.com") == nil)
    }

    @Test func refusedPasswords() async throws {
        let mailbox = try await Mailbox(), store = InMemoryImapCredentialStore()
        await #expect(throws: ImapSignInError.wrongPassword(host: "127.0.0.1")) {
            _ = try await connector(store).signIn(email: "me@example.com", password: "wrong", settings: mailbox.settings)
        }
        #expect(mailbox.smtp.connectionCount == 0, "one refusal is enough")
        mailbox.smtp.password = "different"
        await #expect(throws: ImapSignInError.wrongPassword(host: "127.0.0.1")) {
            _ = try await connector(store).signIn(email: "me@example.com", password: "secret", settings: mailbox.settings)
        }
        #expect(try store.emails().isEmpty, "nothing is saved until both servers agree")
    }

    /// Whenever the user cancels, also while Keychain is saving, only what was there before stays.
    @Test(arguments: [true, false], [true, false]) func cancelledSignInSavesNothing(_ duringSave: Bool, _ wasConnected: Bool) async throws {
        let mailbox = try await Mailbox(), base = InMemoryImapCredentialStore()
        let old = StoredMailbox(email: "me@example.com", password: "old", settings: mailbox.settings)
        if wasConnected { try base.save(old) }
        let store = CancellingStore(base, duringSave: duringSave)
        let connector = ImapConnector(store: store, transport: SwiftMailTransport(allowsPlainText: true, commandTimeout: 3),
                                      network: FakeNetwork(), timing: Mailbox.timing())
        let task = Task { try await connector.signIn(email: "me@example.com", password: "secret", settings: mailbox.settings) }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try base.load(email: "me@example.com") == (wasConnected ? old : nil))
        #expect(store.saves == (duringSave ? (wasConnected ? 2 : 1) : 0))
    }

    @Test func supersededSignInSavesNothing() async throws {
        let mailbox = try await Mailbox(), store = InMemoryImapCredentialStore()
        let transport = GatedTransport(SwiftMailTransport(allowsPlainText: true, commandTimeout: 3))
        let connector = ImapConnector(store: store, transport: transport, network: FakeNetwork(), timing: Mailbox.timing())
        let settings = mailbox.settings
        // Abandoned without being cancelled
        let first = Task { try await connector.signIn(email: "typo@example.com", password: "secret", settings: withUsername(settings)) }
        try await eventually { await transport.gate.isWaiting }
        _ = try await connector.signIn(email: "me@example.com", password: "secret", settings: settings)
        await transport.gate.open()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        #expect(try store.emails() == ["me@example.com"])
    }

    @Test func wrongServers() async throws {
        let mailbox = try await Mailbox(), store = InMemoryImapCredentialStore()
        func fails(_ change: (inout ImapServerSettings) -> Void) async -> ImapSignInError? {
            var settings = mailbox.settings
            change(&settings)
            do { _ = try await connector(store).signIn(email: "me@example.com", password: "secret", settings: settings); return nil }
            catch { return error as? ImapSignInError }
        }
        #expect(await fails { $0.imapPort = 1 } == .unreachable(host: "127.0.0.1", port: 1))
        #expect(await fails { $0.smtpPort = 1 } == .unreachable(host: "127.0.0.1", port: 1))
        #expect(await fails { $0.imapHost = "nope.invalid" } == .hostNotFound(host: "nope.invalid"))
        #expect(await fails { $0.imapPort = 0 } == .invalidInput("A port is a number from 1 to 65535."))
        #expect(await fails { $0.imapHost = " " } != nil)
        #expect(await fails { $0.imapHost = "outlook.office365.com" } == .passwordsNotAccepted(provider: "Outlook"))
        #expect(await fails { $0.username = "a\r\nb" } != nil)
        // An SMTP server where IMAP is expected
        #expect(await fails { $0.imapPort = mailbox.smtp.port } != nil)
        #expect(try store.emails().isEmpty)
    }

    /// The real transport must not send a password to a server without TLS.
    @Test func plainTextServersAreRefused() async throws {
        let mailbox = try await Mailbox(), store = InMemoryImapCredentialStore()
        let strict = ImapConnector(store: store, transport: SwiftMailTransport(allowsPlainText: false, commandTimeout: 3), network: FakeNetwork(), timing: Mailbox.timing())
        for security in ImapSecurity.allCases {
            var settings = mailbox.settings
            settings.imapSecurity = security
            await #expect(throws: ImapSignInError.self) { _ = try await strict.signIn(email: "me@example.com", password: "secret", settings: settings) }
        }
        #expect(!mailbox.imap.commands.contains("LOGIN"))

        // The same for sending
        let credentials = ImapCredentials(email: "me@example.com", secret: .password("secret"), settings: {
            var settings = mailbox.settings; settings.smtpSecurity = .startTLS; return settings
        }())
        await #expect(throws: ImapFailure.self) { _ = try await SwiftMailTransport(allowsPlainText: false, commandTimeout: 3).openSubmission(credentials) }
        #expect(!mailbox.smtp.commands.contains { $0.hasPrefix("AUTH") })
    }
}

/// Cancels the sign-in right before or in the middle of saving, like a user who gives up at the Keychain request.
private final class CancellingStore: ImapCredentialStore {
    private let base: InMemoryImapCredentialStore
    private let duringSave: Bool
    private let count = Mutex(0)
    var saves: Int { count.withLock { $0 } }

    init(_ base: InMemoryImapCredentialStore, duringSave: Bool) { self.base = base; self.duringSave = duringSave }

    private func cancel() { withUnsafeCurrentTask { $0?.cancel() } }
    func emails() throws -> [String] { try base.emails() }
    func load(email: String) throws -> StoredMailbox? {
        if !duringSave { cancel() }
        return try base.load(email: email)
    }
    func save(_ mailbox: StoredMailbox) throws {
        count.withLock { $0 += 1 }
        if duringSave { cancel() }
        try base.save(mailbox)
    }
    func delete(email: String) throws { try base.delete(email: email) }
}

/// Holds the first connection to the outgoing server.
private struct GatedTransport: ImapTransport {
    actor Gate {
        private var isUsed = false
        private var waiting: CheckedContinuation<Void, Never>?
        var isWaiting: Bool { waiting != nil }
        func pass() async {
            if isUsed { return }
            isUsed = true
            await withCheckedContinuation { waiting = $0 }
        }
        func open() { waiting?.resume(); waiting = nil }
    }

    let base: SwiftMailTransport
    let gate = Gate()
    init(_ base: SwiftMailTransport) { self.base = base }
    func openMailbox(_ credentials: ImapCredentials) async throws -> any ImapSession { try await base.openMailbox(credentials) }
    func openSubmission(_ credentials: ImapCredentials) async throws -> any SmtpSession {
        await gate.pass()
        return try await base.openSubmission(credentials)
    }
}
