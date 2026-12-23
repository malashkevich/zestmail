import Foundation
import Testing
import ZestCore
@testable import ZestImap

/// The strict transport over real TLS, on this computer. The certificate is self-signed: that is allowed only for
/// loopback addresses (Proton Mail Bridge).
@Suite struct TLSTests {
    struct NoIdentity: Error {}

    /// A throwaway key and certificate made by the system's openssl.
    private static func identity() throws -> sec_identity_t {
        let directory = FileManager.default.temporaryDirectory.appending(path: "zest-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func openssl(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = directory
            process.standardError = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw NoIdentity() }
        }
        try openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "key.pem", "-out", "cert.pem", "-days", "2", "-subj", "/CN=localhost")
        try openssl("pkcs12", "-export", "-inkey", "key.pem", "-in", "cert.pem", "-out", "id.p12", "-passout", "pass:test")
        let data = try Data(contentsOf: directory.appending(path: "id.p12"))
        var items: CFArray?
        // In memory only: the user's keychain must not be touched
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as CFDictionary
        guard SecPKCS12Import(data as CFData, options, &items) == errSecSuccess,
              let item = (items as? [[CFString: Any]])?.first, let identity = item[kSecImportItemIdentity],
              let result = sec_identity_create(identity as! SecIdentity) else { throw NoIdentity() }
        return result
    }

    @Test func readsAndSendsOverTLS() async throws {
        let imap = FakeImapServer(), smtp = FakeSmtpServer()
        imap.identity = try Self.identity()
        smtp.identity = try Self.identity()
        imap.addFolder("INBOX"); imap.addFolder("Sent", "\\Sent")
        imap.add(mail("Secure"), to: "INBOX")
        try await imap.start(); try await smtp.start()
        let settings = ImapServerSettings(imapHost: "127.0.0.1", imapPort: imap.port, smtpHost: "127.0.0.1", smtpPort: smtp.port)
        let connector = ImapConnector(store: InMemoryImapCredentialStore(), transport: SwiftMailTransport(commandTimeout: 5), network: FakeNetwork())
        let account = try await connector.signIn(email: "me@example.com", password: "secret", settings: settings)
        #expect(try await account.backend.page(of: .init("INBOX"), before: nil, limit: 5).headers.map(\.subject) == ["Secure"])
        _ = try await account.backend.send(Data(mail("Out", from: "me@example.com", to: "ann@example.com").replacingOccurrences(of: "\n", with: "\r\n").utf8), replyingTo: nil)
        #expect(smtp.messages.count == 1 && imap.messages(in: "Sent").count == 1)
    }
}

/// DNS and the public autoconfiguration database, no mail servers: `ZEST_NETWORK_TESTS=1 swift test --filter SystemNetworkTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ZEST_NETWORK_TESTS"] != nil)) struct SystemNetworkTests {
    @Test func dnsAndDatabase() async throws {
        let network = SystemDiscoveryNetwork()
        #expect(await network.mailExchangers(of: "gmail.com").allSatisfy { $0.hasSuffix(".google.com") })
        #expect(await network.mailExchangers(of: "gmail.com").count > 1)
        #expect(await network.services("_imaps._tcp.gmail.com").first?.target == "imap.gmail.com")
        #expect(await network.mailExchangers(of: "nothing-here.invalid").isEmpty)
        let page = try #require(await network.text(at: URL(string: "https://autoconfig.thunderbird.net/v1.1/posteo.de")!))
        #expect(Autoconfig.parse(page, email: "someone@posteo.de")?.imapPort == 993)
    }

    @Test func manyQueriesAtOnce() async {
        let network = SystemDiscoveryNetwork()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<40 { group.addTask { _ = await network.mailExchangers(of: index % 2 == 0 ? "gmail.com" : "x\(index).invalid") } }
        }
        // Closing the queries must not crash after their time is up
        try? await Task.sleep(for: .seconds(5))
    }
}

@Suite struct LocalNetworkTests {
    @Test func portsAndAddresses() async throws {
        let server = FakeSmtpServer()
        try await server.start()
        let network = SystemDiscoveryNetwork()
        #expect(await network.accepts(host: "127.0.0.1", port: server.port))
        #expect(await network.accepts(host: "127.0.0.1", port: 1) == false)
        #expect(await network.isPrivate(host: "localhost"))
    }
}
