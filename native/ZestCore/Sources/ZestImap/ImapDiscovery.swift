import Foundation
import ZestAuth

// Finding the servers by the address. The app asks everyone who may know at the same time and believes the most
// trustworthy answer, not the quickest. Only if nobody knows does it knock on doors.

/// The network that discovery needs; tests answer instead of it.
protocol DiscoveryNetwork: Sendable {
    /// The text at the address, nil for any failure.
    func text(at url: URL) async -> String?
    /// Mail servers of the domain, the most preferred first.
    func mailExchangers(of domain: String) async -> [String]
    /// Servers of the service, "_imaps._tcp.example.com".
    func services(_ name: String) async -> [ServiceRecord]
    func accepts(host: String, port: Int) async -> Bool
    /// Whether the name leads into a local network.
    func isPrivate(host: String) async -> Bool
}

struct ServiceRecord: Sendable, Equatable {
    var priority: Int, weight: Int, port: Int, target: String
}

struct ImapDiscovery: Sendable {
    let network: any DiscoveryNetwork

    func settings(for email: String) async -> ImapServerSettings? {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let domain = MailDomain.of(email) else { return nil }
        if let provider = ImapProvider.byDomain(domain) { return provider.settings }

        let known = await mostTrusted([
            { @Sendable in await page("https://autoconfig.\(domain)/mail/config-v1.1.xml", for: email, tellingAddress: true) },
            { @Sendable in await page("https://\(domain)/.well-known/autoconfig/mail/config-v1.1.xml", for: email, tellingAddress: true) },
            { @Sendable in await database(domain, email) },
            { @Sendable in await host(of: domain, email) },
            { @Sendable in await serviceSettings(domain) },
        ])
        if let known { return known }
        return await guess(domain)
    }

    /// Runs everything at once and returns the first answer in the order of the list. What is no longer needed is
    /// cancelled.
    private func mostTrusted<T: Sendable>(_ sources: [@Sendable () async -> T?]) async -> T? {
        await withTaskGroup(of: (Int, T?).self) { group in
            for (index, source) in sources.enumerated() { group.addTask { (index, await source()) } }
            var answers: [Int: T?] = [:], next = 0
            for await (index, answer) in group {
                answers[index] = .some(answer)
                while let ready = answers[next] {
                    if let ready { group.cancelAll(); return ready }
                    next += 1
                }
            }
            return nil
        }
    }

    /// Whoever keeps the domain's mail: a known provider or a hosting company from the database.
    private func host(of domain: String, _ email: String) async -> ImapServerSettings? {
        let exchangers = await network.mailExchangers(of: domain)
        if let provider = ImapProvider.byMX(exchangers) { return provider.settings }
        guard let company = exchangers.first.map(MailDomain.base), company.contains("."), company != domain else { return nil }
        return await database(company, email)
    }

    /// Thunderbird's public database. It learns the domain only, never the address.
    private func database(_ domain: String, _ email: String) async -> ImapServerSettings? {
        await page("https://autoconfig.thunderbird.net/v1.1/\(domain)", for: email, tellingAddress: false)
    }

    private func isPublic(_ settings: ImapServerSettings) async -> Bool {
        async let imap = network.isPrivate(host: settings.imapHost)
        async let smtp = network.isPrivate(host: settings.smtpHost)
        let isPrivate = await (imap, smtp)
        return !isPrivate.0 && !isPrivate.1
    }

    /// - Parameter tellingAddress: the domain's own server may answer differently for different people.
    private func page(_ address: String, for email: String, tellingAddress: Bool) async -> ImapServerSettings? {
        guard var url = URL(string: address) else { return nil }
        if tellingAddress { url.append(queryItems: [URLQueryItem(name: "emailaddress", value: email)]) }
        guard let text = await network.text(at: url), let settings = Autoconfig.parse(text, email: email),
              await isPublic(settings) else { return nil }
        return settings
    }

    /// RFC 6186.
    private func serviceSettings(_ domain: String) async -> ImapServerSettings? {
        async let imaps = network.services("_imaps._tcp.\(domain)")
        async let imap = network.services("_imap._tcp.\(domain)")
        async let submissions = network.services("_submissions._tcp.\(domain)")
        async let submission = network.services("_submission._tcp.\(domain)")
        func pick(_ secure: [ServiceRecord], _ plain: [ServiceRecord]) -> ImapProvider.Server? {
            if let best = Self.best(secure) { return .init(best.target, best.port, .tls) }
            // A port that is always inside TLS can be published under the plain name
            return Self.best(plain).map { .init($0.target, $0.port, .usual(forPort: $0.port)) }
        }
        guard let incoming = await pick(imaps, imap), let outgoing = await pick(submissions, submission) else { return nil }
        let settings = ImapServerSettings(imapHost: incoming.host, imapPort: incoming.port, imapSecurity: incoming.security,
                                          smtpHost: outgoing.host, smtpPort: outgoing.port, smtpSecurity: outgoing.security)
        return await isPublic(settings) ? settings : nil
    }

    /// "." as the target means the service is deliberately absent.
    static func best(_ records: [ServiceRecord]) -> ServiceRecord? {
        records.map { record in
            var record = record
            if record.target.hasSuffix(".") { record.target.removeLast() }
            return record
        }
        .filter { !$0.target.isEmpty && $0.port > 0 }
        .min { ($0.priority, -$0.weight) < ($1.priority, -$1.weight) }
    }

    /// Names that administrators usually choose, and the domain itself.
    private func guess(_ domain: String) async -> ImapServerSettings? {
        async let incoming = answering(["imap.\(domain)", "mail.\(domain)", domain], ports: [993])
        async let outgoing = answering(["smtp.\(domain)", "mail.\(domain)", domain], ports: [465, 587])
        guard let imap = await incoming, let smtp = await outgoing else { return nil }
        let settings = ImapServerSettings(imapHost: imap.host, imapPort: imap.port, imapSecurity: imap.security,
                                          smtpHost: smtp.host, smtpPort: smtp.port, smtpSecurity: smtp.security)
        return await isPublic(settings) ? settings : nil
    }

    private func answering(_ hosts: [String], ports: [Int]) async -> ImapProvider.Server? {
        let network = network
        return await mostTrusted(ports.flatMap { port in
            hosts.map { host in
                { @Sendable in await network.accepts(host: host, port: port) ? .init(host, port, .usual(forPort: port)) : nil }
            }
        })
    }
}

/// Thunderbird's description of a mailbox.
enum Autoconfig {
    private static let maxLength = 64 << 10

    static func parse(_ text: String, email: String) -> ImapServerSettings? {
        guard text.utf8.count <= maxLength, text.contains("<clientConfig") else { return nil }
        let reader = Reader()
        let parser = XMLParser(data: Data(text.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        // What was read before an error in the markup is still useful
        parser.parse()

        let at = email.lastIndex(of: "@") ?? email.endIndex
        func fill(_ value: String) -> String {
            value.replacingOccurrences(of: "%EMAILADDRESS%", with: email)
                .replacingOccurrences(of: "%EMAILLOCALPART%", with: String(email[..<at]))
                .replacingOccurrences(of: "%EMAILDOMAIN%", with: String(email[at...].dropFirst()))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func pick(_ type: String) -> (server: ImapProvider.Server, username: String?)? {
            let usable = reader.servers.filter { $0["type"]?.lowercased() == type }.compactMap { fields -> (server: ImapProvider.Server, username: String?)? in
                guard let host = fields["hostname"].map(fill), !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0 == "/" }),
                      let port = fields["port"].flatMap({ Int(fill($0)) }), (1...65535).contains(port) else { return nil }
                // Without encryption the password would be visible to everyone on the way
                let security: ImapSecurity
                switch fields["socketType"]?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
                case "SSL", "TLS": security = .tls
                case "STARTTLS": security = .startTLS
                default: return nil
                }
                return (.init(host, port, security), fields["username"].map(fill))
            }
            return usable.first { $0.server.security == .tls } ?? usable.first
        }
        guard let imap = pick("imap"), let smtp = pick("smtp") else { return nil }
        let username = imap.username.flatMap { $0.isEmpty || $0.lowercased() == email.lowercased() ? nil : $0 }
        return ImapServerSettings(imapHost: imap.server.host, imapPort: imap.server.port, imapSecurity: imap.server.security,
                                  smtpHost: smtp.server.host, smtpPort: smtp.server.port, smtpSecurity: smtp.server.security,
                                  username: username)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var servers: [[String: String]] = []
        private var current: [String: String]?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            if name == "incomingServer" || name == "outgoingServer" { current = ["type": attributes["type"] ?? ""] }
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name == "incomingServer" || name == "outgoingServer" {
                if let current { servers.append(current) }
                current = nil
            } else if current != nil, current?[name] == nil {
                current?[name] = text
            }
            text = ""
        }
    }
}
