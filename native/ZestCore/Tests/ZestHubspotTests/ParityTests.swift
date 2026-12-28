import Foundation
import Synchronization
import Testing
import ZestAuth
import ZestCore
@testable import ZestHubspot

/// Replays recorded conversations with HubSpot (made-up data): the service must send the same requests and come to the
/// same results. The recording has no requests for the companies' logos.
struct ParityTests {
    struct Fixture: Decodable {
        struct Address: Decodable {
            var name: String?
            var address: String
            var value: EmailAddress { EmailAddress(name: name, email: address) }
        }
        struct Message: Decodable {
            var messageId: String, subject: String, html: String?, text: String?, date: String, sent: Bool
            var from: Address, to: [Address], cc: [Address]
            var value: LoggableMessage {
                LoggableMessage(messageID: messageId, subject: subject, html: html, text: text, date: CrmMapping.date(date)!, sent: sent,
                                from: from.value, to: to.map(\.value), cc: cc.map(\.value))
            }
        }
        struct Exchange: Decodable { var method: String, path: String, query: [String: String], body: JSON, status: Int, response: JSON }
        struct Scenario: Decodable { var result: JSON, exchanges: [Exchange] }
        var mailbox: String, user: String, message: Message, old: Message, scenarios: [String: Scenario]
    }

    static let fixture: Fixture = {
        let url = Bundle.module.url(forResource: "recorded-exchanges", withExtension: "json", subdirectory: "Fixtures")!
        return try! JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }()

    static let names = fixture.scenarios.keys.sorted()

    @Test(arguments: names) func sameRequestsAndResult(_ name: String) async throws {
        let f = Self.fixture, scenario = try #require(f.scenarios[name])
        let replay = Replay(scenario.exchanges)
        let store = InMemoryHubspotStore(HubspotConnection(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture, portalID: 1_111_111,
                                                           user: f.user, scopes: HubspotConfig.scopes))
        let service = HubspotService(config: .init(clientID: "", clientSecret: ""), mailbox: f.mailbox, store: store, logged: InMemoryLoggedEmails(),
                                     transport: replay, authorizer: .init { _ in throw CancellationError() })
        let message = f.message.value
        let result: JSON
        switch name {
        case "person": result = JSON(try await service.person("ada@engines.example"))
        case "personWithoutName": result = JSON(try await service.person("bob@engines.example"))
        case "unknownPerson": result = JSON(try await service.person("nobody@engines.example"))
        case "createContact": result = JSON(try await service.createContact("new@engines.example", name: "Mary Ann \"Mae\" Evans"))
        case "createExistingContact": result = JSON(try await service.createContact("bob@engines.example", name: "Bob"))
        case "search": result = .array(try await service.searchRecords("engines").map(JSON.init))
        case "statusNotLogged": result = JSON(try await service.messageStatus(message))
        case "statusFound":
            result = JSON(try await service.messageStatus(f.old.value))
        case "log":
            result = JSON(try await service.log(message, to: [.init(.companies, "302"), .init(.contacts, "501"), .init(.deals, "403"), .init(.contacts, "501")]))
        case "logSent":
            var sent = message
            sent.sent = true; sent.from = EmailAddress(name: "Alex Morgan", email: f.mailbox); sent.to = [message.from]; sent.cc = []; sent.html = nil
            result = JSON(try await service.log(sent, to: [.init(.contacts, "501")]))
        case "logWithoutRecords": result = JSON(try await service.log(message, to: []))
        case "changeAssociations":
            result = JSON(try await service.log(f.old.value, to: [.init(.contacts, "501"), .init(.contacts, "502"), .init(.deals, "403")]))
        default: Issue.record("No Swift side for \(name)"); return
        }
        #expect(result == scenario.result)
        #expect(replay.unexpected == [])
        // Once the message is found, the suggestions are no longer needed: the port may stop asking for them.
        if name != "statusFound" { #expect(replay.left == []) }
    }
}

/// Gives the recorded answers to the recorded requests.
private final class Replay: HTTPTransport {
    private let queues: Mutex<[String: [(Int, JSON)]]>
    private let unknown = Mutex<[String]>([])

    init(_ exchanges: [ParityTests.Fixture.Exchange]) {
        var queues: [String: [(Int, JSON)]] = [:]
        for e in exchanges { queues[Self.key(e.method, e.path, e.query, e.body), default: []].append((e.status, e.response)) }
        self.queues = Mutex(queues)
    }

    var unexpected: [String] { unknown.withLock { $0 } }
    var left: [String] { queues.withLock { $0.filter { !$0.value.isEmpty }.keys.sorted() } }

    static func key(_ method: String, _ path: String, _ query: [String: String], _ body: JSON) -> String {
        "\(method) \(path) \(query.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")) \(body.canonical)"
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer a")
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        var body = try request.httpBody.map { try JSONDecoder().decode(JSON.self, from: $0) } ?? .null
        if url.path().hasPrefix("/crm/objects/2026-09/companies/"), case var .object(fields) = body, case let .array(names) = fields["properties"] {
            fields["properties"] = .array(names.filter { $0 != .string("hs_logo_url") })
            body = .object(fields)
        }
        let key = Self.key(request.httpMethod!, url.path(), query, body)
        let answer = queues.withLock { queues in queues[key]?.isEmpty == false ? queues[key]!.removeFirst() : nil }
        guard let (status, json) = answer else {
            unknown.withLock { $0.append(key) }
            throw URLError(.badServerResponse)
        }
        let data = json == .null ? Data() : try JSONEncoder().encode(json)
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

// MARK: - JSON

enum JSON: Hashable, Codable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSON]), object([String: JSON])

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let v = try? value.decode(Bool.self) { self = .bool(v) }
        else if let v = try? value.decode(Double.self) { self = .number(v) }
        else if let v = try? value.decode(String.self) { self = .string(v) }
        else if let v = try? value.decode([JSON].self) { self = .array(v) }
        else { self = .object(try value.decode([String: JSON].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case let .bool(v): try value.encode(v)
        case let .number(v): try value.encode(v)
        case let .string(v): try value.encode(v)
        case let .array(v): try value.encode(v)
        case let .object(v): try value.encode(v)
        }
    }

    /// Text that is equal for equal values. A string holding JSON (hs_email_headers) is compared as JSON.
    var canonical: String {
        switch self {
        case let .string(v) where v.hasPrefix("{"):
            (try? JSONDecoder().decode(JSON.self, from: Data(v.utf8)))?.canonical ?? v
        case let .array(v): "[" + v.map(\.canonical).joined(separator: ",") + "]"
        case let .object(v): "{" + v.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value.canonical)" }.joined(separator: ",") + "}"
        default: "\(self)"
        }
    }

    /// Like JSON.stringify: a missing value leaves no key.
    private static func fields(_ pairs: [String: JSON?]) -> JSON { .object(pairs.compactMapValues { $0 }) }

    init(_ c: CrmContact) {
        self = Self.fields(["id": .string(c.id), "name": .string(c.name), "email": .string(c.email), "jobTitle": c.jobTitle.map(JSON.string),
                            "company": c.company.map(JSON.string), "phone": c.phone.map(JSON.string), "lifecycleStage": c.lifecycleStage.map(JSON.string),
                            "leadStatus": c.leadStatus.map(JSON.string), "owner": c.owner.map(JSON.string),
                            "lastContacted": c.lastContacted.map { .string(CrmMapping.timestamp($0)) }, "url": .string(c.url.absoluteString)])
    }
    init(_ p: CrmPerson) {
        self = Self.fields([
            "email": .string(p.email), "contact": p.contact.map(JSON.init),
            "companies": .array(p.companies.map { Self.fields(["id": .string($0.id), "name": .string($0.name), "domain": $0.domain.map(JSON.string),
                                                               "url": .string($0.url.absoluteString)]) }),
            "deals": .array(p.deals.map { Self.fields([
                "id": .string($0.id), "name": .string($0.name), "stage": $0.stage.map(JSON.string), "closed": .bool($0.closed), "won": .bool($0.won),
                "amount": $0.amount.map(JSON.number), "currency": $0.currency.map(JSON.string),
                "closeDate": $0.closeDate.map { .string(CrmMapping.timestamp($0)) }, "url": .string($0.url.absoluteString)]) }),
        ])
    }
    init(_ r: CrmRecord) {
        self = Self.fields(["type": .string(r.type.rawValue), "id": .string(r.recordID), "label": .string(r.label), "description": r.description.map(JSON.string)])
    }
    init(_ l: CrmLogged) {
        self = .object(["emailId": .string(l.emailID), "records": .array(l.records.map(JSON.init)), "url": .string(l.url?.absoluteString ?? "")])
    }
    init(_ s: CrmMessageStatus) {
        self = .object(["logged": s.logged.map(JSON.init) ?? .null, "suggestions": .array(s.suggestions.map(JSON.init))])
    }
}
