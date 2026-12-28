import ZestAuth
import ZestCore
import Foundation
import Synchronization

/// HubSpot without a network, for the demo mailbox and tests. It imitates HubSpot's API at the HTTP level, so the
/// whole `HubspotService` works as with the real one. Nothing ever leaves the Mac: an unknown address is a 404.
public final class FakeHubspot: Sendable {
    /// A change someone made in HubSpot, for checks.
    public enum Write: Hashable, Sendable {
        case createContact(email: String)
        case createEmail(id: String, records: Set<CrmRecord.Key>)
        case associate(email: String, CrmRecord.Key)
        case dissociate(email: String, CrmRecord.Key)
    }

    struct State {
        var objects: [String: [String: [String: String]]] = ["contacts": [:], "companies": [:], "deals": [:], "emails": [:]]
        /// contact id → companies and deals.
        var contactLinks: [String: [CrmRecord.Key]] = [:]
        var emailLinks: [String: [CrmRecord.Key]] = [:]
        var owners: [String: [String: String]] = [:]
        var pipelines: [Pipeline] = []
        var nextID = 9000
        var writes: [Write] = []
        var requests: [String] = []
        /// How many next requests fail, and with what.
        var failures: [Int] = []
        var isOffline = false
    }

    static let portal = 1_111_111
    static let user = "alex@zestmail.example"

    /// A white N on teal, 64 × 64.
    static let logo = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAwklEQVR42u3ZQQ6AIAxEUW7ghT2Bl9a9ESihhU78hrXOSxpS23Kcl/QpAAAAAAAAAAAAAH4EuOuPy3t2AoY+nxRgTwAgDGAMkRpgyQEgGNCNIgBopwGwBNAIJAOoZQKwEPAZKx1gtM/LCBhqtvUAr3BJAXZDXoCxkFQB3WJLAbAYsgO6haQN8BptxAIc+45tAMfuFcDE/S0PcPyTBjBxf8sDHKd6AAJmujIAxw0DgID90goAW0oAAAAAAAAAAAAAbucB25dTspv70i0AAAAASUVORK5CYII=")!

    let state: Mutex<State>
    private let delay: Duration

    init(_ state: State = State(), delay: Duration = .zero) { self.state = Mutex(state); self.delay = delay }

    public var writes: [Write] { state.withLock { $0.writes } }
    /// "METHOD /path" of every API request.
    public var requests: [String] { state.withLock { $0.requests } }
    public func setOffline(_ isOffline: Bool) { state.withLock { $0.isOffline = isOffline } }
    /// The next requests to the API get these answers.
    public func failNext(_ statuses: Int...) { state.withLock { $0.failures += statuses } }

    /// - Parameter connected: whether there is a saved connection at launch.
    public func service(mailbox: String, logged: any LoggedEmails, connected: Bool) -> HubspotService {
        let connection = HubspotConnection(accessToken: "demo", refreshToken: "demo", expiresAt: Date().addingTimeInterval(1800),
                                           portalID: Self.portal, hubDomain: "demo.hubspot.example", user: Self.user, scopes: HubspotConfig.scopes)
        return HubspotService(config: HubspotConfig(clientID: "demo", clientSecret: "demo"), mailbox: mailbox,
                              store: InMemoryHubspotStore(connected ? connection : nil), logged: logged, transport: self,
                              authorizer: HubspotAuthorizer { _ in
                                  try await Task.sleep(for: .milliseconds(600))
                                  return ("demo", "http://localhost")
                              })
    }

    /// People from the demo mailbox: some with companies and deals, some not in HubSpot. One received message is
    /// already logged, as if by a colleague.
    public static func demo(_ dataset: FakeDataset, delay: Duration = .milliseconds(150)) -> FakeHubspot {
        var state = State()
        state.owners = ["71": ["firstName": "Alex", "lastName": "Morgan", "email": user], "72": ["firstName": "Grace", "lastName": "Hopper"]]
        state.pipelines = [Pipeline(id: "default", stages: [
            .init(id: "qualifiedtobuy", label: "Qualified to buy"), .init(id: "contractsent", label: "Contract sent"),
            .init(id: "closedwon", label: "Closed won"), .init(id: "closedlost", label: "Closed lost"),
        ])]
        state.objects["companies"] = [
            "301": ["name": "Northwind Traders", "domain": "northwind.example",
                    "hs_logo_url": "https://na1.hubspot-logos.com/northwind"],
            "302": ["name": "Contoso", "domain": "contoso.example"],
            "303": ["name": "ZestMail", "domain": "zestmail.example"],
        ]
        func deal(_ name: String, _ stage: String, _ amount: String?, _ currency: String, _ close: String) -> [String: String] {
            var fields = ["dealname": name, "dealstage": stage, "pipeline": "default", "deal_currency_code": currency, "closedate": close,
                          "hs_is_closed": "\(stage.hasPrefix("closed"))", "hs_is_closed_won": "\(stage == "closedwon")"]
            fields["amount"] = amount
            return fields
        }
        state.objects["deals"] = [
            "401": deal("Northwind — analytics rollout", "contractsent", "48000", "USD", "2027-01-29T00:00:00Z"),
            "402": deal("Northwind — discovery", "closedwon", "12500", "USD", "2026-09-15T00:00:00Z"),
            "403": deal("Contoso — support plan", "qualifiedtobuy", nil, "EUR", "2027-02-12T00:00:00Z"),
        ]
        state.objects["contacts"] = [
            "501": ["firstname": "Priya", "lastname": "Raman", "email": "priya@northwind.example", "jobtitle": "VP Operations",
                    "phone": "+1 415 555 0134", "lifecyclestage": "customer", "hs_lead_status": "IN_PROGRESS", "hubspot_owner_id": "72",
                    "notes_last_contacted": "2026-12-11T09:30:00Z"],
            "502": ["firstname": "Sam", "lastname": "O'Neil", "email": "sam@contoso.example", "jobtitle": "Procurement Lead",
                    "lifecyclestage": "opportunity", "hubspot_owner_id": "71"],
            "503": ["firstname": "Maya", "lastname": "Johnson", "email": "maya@contoso.example", "lifecyclestage": "lead"],
        ]
        state.contactLinks = [
            "501": [.init(.companies, "303"), .init(.companies, "301"), .init(.deals, "402"), .init(.deals, "401")],
            "502": [.init(.companies, "302"), .init(.deals, "403")],
            "503": [.init(.companies, "302")],
        ]
        if let message = dataset.messages.filter({ $0.from.email == "sam@contoso.example" && $0.location == .role(.inbox) }).max(by: { $0.date < $1.date }) {
            state.objects["emails"] = ["801": [
                "hs_email_subject": message.subject, "hs_timestamp": CrmMapping.timestamp(message.date),
                "hs_email_headers": #"{"from":{"email":"sam@contoso.example"}}"#,
            ]]
            state.emailLinks["801"] = [.init(.contacts, "502"), .init(.companies, "302")]
        }
        return FakeHubspot(state, delay: delay)
    }
}

final class InMemoryHubspotStore: HubspotConnectionStore {
    private let value: Mutex<HubspotConnection?>
    init(_ connection: HubspotConnection? = nil) { value = Mutex(connection) }
    func load() throws -> HubspotConnection? { value.withLock { $0 } }
    func save(_ connection: HubspotConnection) throws { value.withLock { $0 = connection } }
    func delete() throws { value.withLock { $0 = nil } }
}

/// `LoggedEmails` in memory, for tests.
public final class InMemoryLoggedEmails: LoggedEmails {
    private let ids = Mutex<[String: String]>([:])
    public init() {}
    public func loggedEmail(_ messageKey: String) async throws -> String? { ids.withLock { $0[messageKey] } }
    public func rememberLoggedEmail(_ messageKey: String, _ emailID: String?) async throws { ids.withLock { $0[messageKey] = emailID } }
}

// MARK: - HTTP

extension FakeHubspot: HTTPTransport {
    package func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if delay > .zero { try await Task.sleep(for: delay) }
        if state.withLock({ $0.isOffline }) { throw URLError(.notConnectedToInternet) }
        let url = request.url!
        if url.host() == "na1.hubspot-logos.com" {
            return (Self.logo, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        let (status, json): (Int, [String: Any])
        switch url.host() {
        case "api.hubapi.com" where url.path() == HubspotEndpoints.token.path():
            (status, json) = (200, ["access_token": "demo", "refresh_token": "demo", "expires_in": 1800])
        case "api.hubapi.com" where url.path() == HubspotEndpoints.introspect.path():
            (status, json) = (200, ["active": true, "hub_id": Self.portal, "hub_domain": "demo.hubspot.example", "user": Self.user,
                                    "scopes": HubspotConfig.scopes])
        case "api.hubapi.com":
            (status, json) = answer(request, url)
        default:
            (status, json) = (404, ["message": "not HubSpot"])
        }
        let data = status == 204 ? Data() : try JSONSerialization.data(withJSONObject: json)
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }

    private func answer(_ request: URLRequest, _ url: URL) -> (Int, [String: Any]) {
        let method = request.httpMethod ?? "GET"
        let parts = url.path(percentEncoded: false).split(separator: "/").map(String.init)
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        return state.withLock { state in
            state.requests.append("\(method) \(url.path())")
            if !state.failures.isEmpty { return (state.failures.removeFirst(), ["message": "Asked to fail"]) }

            func object(_ type: String, _ id: String) -> [String: Any]? {
                state.objects[type]?[id].map { ["id": id, "properties": $0] }
            }
            func list(_ type: String, where matches: ([String: String]) -> Bool) -> [[String: Any]] {
                (state.objects[type] ?? [:]).filter { matches($0.value) }.keys.sorted().compactMap { object(type, $0) }
            }
            switch (method, parts.count) {
            case ("GET", 4) where parts[1] == "pipelines":
                return (200, ["results": state.pipelines.map { pipeline in
                    ["id": pipeline.id, "stages": pipeline.stages.map { ["id": $0.id, "label": $0.label] }] as [String: Any]
                }])
            case ("GET", 3) where parts[1] == "owners":
                return (200, ["results": state.owners.filter { $0.value["email"] == query["email"] }.map { $0.value.merging(["id": $0.key]) { $1 } }])
            case ("GET", 4) where parts[1] == "owners":
                return state.owners[parts[3]].map { (200, $0.merging(["id": parts[3]]) { $1 }) } ?? (404, ["message": "No owner"])

            // /crm/objects/{version}/{type}/search
            case ("POST", 5) where parts[4] == "search":
                let limit = body["limit"] as? Int ?? 10
                if let text = (body["query"] as? String)?.lowercased() {
                    return (200, ["results": Array(list(parts[3]) { $0.values.contains { $0.lowercased().contains(text) } }.prefix(limit))])
                }
                let filters = ((body["filterGroups"] as? [[String: Any]])?.first?["filters"] as? [[String: String]]) ?? []
                return (200, ["results": Array(list(parts[3]) { fields in
                    !filters.isEmpty && filters.allSatisfy { filter in
                        let value = filter["propertyName"].flatMap { fields[$0] }
                        if filter["operator"] == "EQ" { return value == filter["value"] }
                        guard let time = CrmMapping.date(value).map(CrmMapping.milliseconds), let low = filter["value"].flatMap(Int64.init),
                              let high = filter["highValue"].flatMap(Int64.init) else { return false }
                        return (low...high).contains(time)
                    }
                }.prefix(limit))])
            // /crm/objects/{version}/{type}/batch/read
            case ("POST", 6) where parts[4] == "batch":
                let ids = (body["inputs"] as? [[String: String]] ?? []).compactMap { $0["id"] }
                return (200, ["results": ids.compactMap { object(parts[3], $0) }])
            // /crm/objects/{version}/contacts/{id}/associations/{type}
            case ("GET", 7) where parts[3] == "contacts":
                return (200, ["results": (state.contactLinks[parts[4]] ?? []).filter { $0.type.rawValue == parts[6] }
                    .map { ["toObjectId": Int($0.id) ?? 0] }])
            case ("GET", 5) where parts[3] == "contacts" && query["idProperty"] == "email":
                return list("contacts") { $0["email"] == parts[4] }.first.map { (200, $0) } ?? (404, ["message": "No contact"])
            case ("GET", 5) where parts[3] == "emails":
                guard let email = object("emails", parts[4]) else { return (404, ["message": "No email"]) }
                var links: [String: Any] = [:]
                for (type, items) in Dictionary(grouping: state.emailLinks[parts[4]] ?? [], by: \.type) {
                    links[type.rawValue] = ["results": items.map { ["id": $0.id, "type": "email_to_\(type.rawValue)"] }]
                }
                return (200, email.merging(links.isEmpty ? [:] : ["associations": links]) { $1 })

            case ("POST", 4) where parts[3] == "contacts":
                let fields = body["properties"] as? [String: String] ?? [:]
                guard let email = fields["email"] else { return (400, ["message": "No email"]) }
                if state.objects["contacts"]?.values.contains(where: { $0["email"] == email }) == true { return (409, ["message": "Contact already exists"]) }
                let id = Self.next(&state)
                state.objects["contacts"]?[id] = fields
                state.writes.append(.createContact(email: email))
                return (201, ["id": id, "properties": fields])
            case ("POST", 4) where parts[3] == "emails":
                var links: [CrmRecord.Key] = []
                for item in body["associations"] as? [[String: Any]] ?? [] {
                    let number = (item["types"] as? [[String: Any]])?.first?["associationTypeId"] as? Int
                    guard let to = (item["to"] as? [String: String])?["id"], let type = CrmRecordType.allCases.first(where: { $0.emailAssociationType == number }),
                          object(type.rawValue, to) != nil else { return (400, ["message": "Bad association"]) }
                    links.append(.init(type, to))
                }
                let id = Self.next(&state)
                state.objects["emails"]?[id] = body["properties"] as? [String: String] ?? [:]
                state.emailLinks[id] = links
                state.writes.append(.createEmail(id: id, records: Set(links)))
                return (201, ["id": id])
            // /crm/objects/{version}/emails/{id}/associations/default/{type}/{id}, without "default" to delete
            case ("PUT", 9), ("DELETE", 8):
                guard parts[3] == "emails", object("emails", parts[4]) != nil, let type = CrmRecordType(rawValue: parts[parts.count - 2]),
                      let id = parts.last, method == "DELETE" || object(type.rawValue, id) != nil else { return (404, ["message": "Not found"]) }
                let key = CrmRecord.Key(type, id)
                state.emailLinks[parts[4], default: []].removeAll { $0 == key }
                if method == "PUT" { state.emailLinks[parts[4], default: []].append(key) }
                state.writes.append(method == "PUT" ? .associate(email: parts[4], key) : .dissociate(email: parts[4], key))
                return (method == "PUT" ? 200 : 204, [:])
            default:
                return (404, ["message": "Unknown request"])
            }
        }
    }

    private static func next(_ state: inout State) -> String {
        state.nextID += 1
        return String(state.nextID)
    }
}
