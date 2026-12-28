import ZestAuth
import ZestCore
import Foundation

/// Which messages are in HubSpot: Message-ID → the id of the email record. The app keeps it in the database.
public protocol LoggedEmails: Sendable {
    func loggedEmail(_ messageKey: String) async throws -> String?
    /// nil forgets the message.
    func rememberLoggedEmail(_ messageKey: String, _ emailID: String?) async throws
}

/// A mailbox's HubSpot: the connection, who people are, logging mail. A port of server/utils/hubspot.ts,
/// hubspot-crm.ts and hubspot-log.ts.
///
/// Only `createContact` and `log` write to HubSpot, and only when the user asks.
public actor HubspotService {
    private let config: HubspotConfig
    private let mailbox: String
    private let store: any HubspotConnectionStore
    private let logged: any LoggedEmails
    private let transport: any HTTPTransport
    private let authorizer: HubspotAuthorizer
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private var connection: HubspotConnection?
    private var isLoaded = false
    /// Changes when the connection is made or removed: a late renewal must not bring the old one back.
    private var generation = 0
    private var renewal: Task<HubspotConnection, any Error>?

    // People change, so they are asked again after a couple of minutes, or at once after a change made here.
    private var people: Memo<CrmPerson>
    private var lookups: [String: Task<CrmPerson, any Error>] = [:]
    private var stages: Memo<[String: String]>
    private var ownerNames: Memo<String?>
    private var ownerIDs: Memo<String?>
    private var misses: Memo<Bool>

    /// - Parameter openURL: opens HubSpot's approval page in the browser.
    public init(config: HubspotConfig, mailbox: String, logged: any LoggedEmails, openURL: @escaping @Sendable (URL) -> Void) {
        self.init(config: config, mailbox: mailbox, store: KeychainHubspotStore(mailbox: mailbox), logged: logged,
                  transport: URLSessionTransport(), authorizer: .browser(openURL: openURL))
    }

    init(config: HubspotConfig, mailbox: String, store: any HubspotConnectionStore, logged: any LoggedEmails,
         transport: any HTTPTransport, authorizer: HubspotAuthorizer, now: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.config = config; self.mailbox = mailbox.lowercased(); self.store = store; self.logged = logged
        self.transport = transport; self.authorizer = authorizer; self.now = now; self.sleep = sleep
        people = Memo(lifetime: 2 * 60, now: now)
        stages = Memo(lifetime: 10 * 60, now: now)
        ownerNames = Memo(lifetime: 10 * 60, now: now)
        ownerIDs = Memo(lifetime: 30 * 60, now: now)
        misses = Memo(lifetime: 2 * 60, now: now)
    }

    /// Deletes the saved connection of a mailbox that is no longer on this Mac.
    public static func forget(mailbox: String) { try? KeychainHubspotStore(mailbox: mailbox).delete() }

    // MARK: - Connection

    public func status() -> HubspotStatus {
        guard let connection = current() else { return HubspotStatus() }
        return HubspotStatus(isConnected: true, needsReconnect: connection.needsReconnect || !connection.missingScopes().isEmpty,
                             portalID: connection.portalID, hubDomain: connection.hubDomain, user: connection.user)
    }

    /// Sends the user to HubSpot to approve and waits for the answer.
    public func connect() async throws -> HubspotStatus {
        do {
            let (code, redirectURI) = try await authorizer.authorize(config)
            try Task.checkCancellation()
            let response = try await tokenRequest([("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI)])
            let tokens = try response.tokens(now: now())
            let account = try await introspect(tokens.access)
            guard let portal = account.hub_id ?? response.hub_id else { throw HubspotError.refused("no account in the answer") }
            try Task.checkCancellation()
            let new = HubspotConnection(accessToken: tokens.access, refreshToken: tokens.refresh, expiresAt: tokens.expiresAt,
                                        portalID: portal, hubDomain: account.hub_domain, user: account.user,
                                        scopes: account.scopes ?? response.scopes)
            try store.save(new)
            replace(with: new)
            HubspotLog.event("connect: done")
            return status()
        } catch {
            HubspotLog.failure("connect failed: \(type(of: error))")
            throw error
        }
    }

    /// Forgets the tokens here. The app stays listed in HubSpot under Connected Apps until removed there.
    public func disconnect() throws {
        try store.delete()
        replace(with: nil)
        HubspotLog.event("disconnected")
    }

    private func current() -> HubspotConnection? {
        if !isLoaded {
            do {
                connection = try store.load()
                isLoaded = true
            } catch {
                // The user may have declined the Keychain request: ask again next time.
                HubspotLog.failure("can't read the saved connection: \(error)")
            }
        }
        return connection
    }

    private func replace(with new: HubspotConnection?) {
        generation += 1
        connection = new
        isLoaded = true
        renewal = nil
        lookups = [:]
        people.removeAll(); stages.removeAll(); ownerNames.removeAll(); ownerIDs.removeAll(); misses.removeAll()
    }

    /// One renewal at a time: requests that find the token expiring together wait for the same one.
    private func renew(_ previous: HubspotConnection) async throws -> HubspotConnection {
        guard let connection else { throw HubspotError.notConnected }
        // Another request has already renewed it.
        if connection.accessToken != previous.accessToken { return connection }
        if let renewal { return try await renewal.value }
        let started = generation
        let task = Task {
            let response = try await tokenRequest([("grant_type", "refresh_token"), ("refresh_token", previous.refreshToken)])
            let tokens = try response.tokens(previousRefresh: previous.refreshToken, now: now())
            guard generation == started else { throw HubspotError.notConnected }
            var fresh = previous
            fresh.accessToken = tokens.access; fresh.refreshToken = tokens.refresh; fresh.expiresAt = tokens.expiresAt
            self.connection = fresh
            try? store.save(fresh)
            return fresh
        }
        renewal = task
        defer { if generation == started { renewal = nil } }
        return try await task.value
    }

    private func form(_ url: URL, _ fields: [(String, String)]) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(URLEncoding.form([("client_id", config.clientID), ("client_secret", config.clientSecret)] + fields).utf8)
        let (data, response) = try await transport.send(request)
        HubspotLog.exchange("POST", url.path(), response.statusCode)
        return (data, response.statusCode)
    }

    private func tokenRequest(_ fields: [(String, String)]) async throws -> HubspotTokenResponse {
        let (data, status) = try await form(HubspotEndpoints.token, fields)
        let response = (try? JSONDecoder().decode(HubspotTokenResponse.self, from: data)) ?? HubspotTokenResponse()
        if (200..<300).contains(status), response.access_token?.isEmpty == false { return response }
        let renewing = fields.contains { $0 == ("grant_type", "refresh_token") }
        if renewing, response.isRefusedGrant(status: status) { throw HubspotError.needsReconnect }
        let message = response.message ?? response.error_description ?? response.error ?? "HubSpot answered \(status)"
        throw renewing || status == 429 || status >= 500 ? HubspotError.api(status: status, message: message) : .refused(message)
    }

    private struct Introspection: Decodable {
        var active: Bool?, hub_id: Int?, user: String?, hub_domain: String?, scopes: [String]?
    }

    /// Which HubSpot account and user the token is for.
    private func introspect(_ token: String) async throws -> Introspection {
        let (data, status) = try await form(HubspotEndpoints.introspect, [("token_type_hint", "access_token"), ("token", token)])
        guard (200..<300).contains(status), let answer = try? JSONDecoder().decode(Introspection.self, from: data),
              answer.active != false else { throw HubspotError.refused("couldn’t say which account was connected (\(status))") }
        return answer
    }

    // MARK: - Requests

    private var client: HubspotClient {
        HubspotClient(transport: transport, load: { await self.current() }, renew: { try await self.renew($0) }, now: now, sleep: sleep)
    }

    @discardableResult
    private func send(_ method: HubspotClient.Method = .get, _ path: String, query: [(String, String)] = [],
                      body: (any Encodable & Sendable)? = nil) async throws -> Data {
        let started = generation
        do {
            return try await client.send(method, path, query: query, body: body.map { try JSONEncoder().encode($0) })
        } catch HubspotError.needsReconnect {
            if generation == started, var refused = connection, !refused.needsReconnect {
                refused.needsReconnect = true
                connection = refused
                try? store.save(refused)
            }
            throw HubspotError.needsReconnect
        }
    }

    private func fetch<T: Decodable & Sendable>(_ type: T.Type, _ method: HubspotClient.Method = .get, _ path: String,
                                                query: [(String, String)] = [], body: (any Encodable & Sendable)? = nil) async throws -> T {
        let data = try await send(method, path, query: query, body: body)
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            HubspotLog.failure("unexpected answer to \(method.rawValue) \(HubspotLog.redacted(path))")
            throw HubspotError.api(status: 502, message: "Unexpected answer")
        }
    }

    private struct Results<T: Decodable & Sendable>: Decodable, Sendable { var results: [T]? }
    private struct RecordID: Codable, Sendable { var id: String }

    private struct Search: Encodable, Sendable {
        struct Group: Encodable { var filters: [Filter] }
        struct Filter: Encodable { var propertyName: String, `operator`: String, value: String, highValue: String? = nil }
        var query: String?
        var filterGroups: [Group]?
        var properties: [String]
        var limit: Int
    }

    private func search(_ type: String, _ search: Search) async throws -> [HubspotRecord] {
        try await fetch(Results<HubspotRecord>.self, .post, "\(HubspotEndpoints.objects)/\(type)/search", body: search).results ?? []
    }

    private func read(_ type: CrmRecordType, _ ids: [String]) async throws -> [HubspotRecord] {
        struct Batch: Encodable { var properties: [String], inputs: [RecordID] }
        guard !ids.isEmpty else { return [] }
        return try await fetch(Results<HubspotRecord>.self, .post, "\(HubspotEndpoints.objects)/\(type.rawValue)/batch/read",
                               body: Batch(properties: type.properties, inputs: ids.map(RecordID.init))).results ?? []
    }

    // MARK: - People

    /// The picture of a company's logo, or nil. The address is public, so the token isn't sent.
    public nonisolated func logo(_ company: CrmCompany) async -> Data? {
        guard let url = company.logoURL, let (data, response) = try? await transport.send(URLRequest(url: url)),
              response.statusCode == 200, data.count <= 2_000_000 else { return nil }
        return data
    }

    /// Someone by their address: their contact, companies and deals, or no contact.
    public func person(_ email: String, fresh: Bool = false) async throws -> CrmPerson {
        let email = Self.key(email)
        if !fresh {
            if let known = people[email] { return known }
            // The panel and the suggestions ask about the same person at once.
            if let running = lookups[email] { return try await running.value }
        }
        let started = generation
        let task = Task { try await describe(email, findContact(email)) }
        lookups[email] = task
        defer { if lookups[email] == task { lookups[email] = nil } }
        let person = try await task.value
        if generation == started { people[email] = person }
        return person
    }

    /// Creates the contact, only ever from the Create button. Someone already there is just returned.
    public func createContact(_ email: String, name: String?) async throws -> CrmPerson {
        struct New: Encodable { var properties: [String: String] }
        let email = Self.key(email)
        var record = try await findContact(email)
        if record == nil {
            var properties = ["email": email]
            let (first, last) = CrmMapping.splitName(name, email: email)
            properties["firstname"] = first
            properties["lastname"] = last
            do {
                try await send(.post, "\(HubspotEndpoints.objects)/contacts", body: New(properties: properties))
            } catch HubspotError.api(status: 409, _, _) {
                // Created a moment ago and not yet in search: HubSpot says it exists, which is fine.
            }
            people[email] = nil
            // HubSpot's search takes a moment to see a new contact: read it back by email directly.
            record = try await fetch(HubspotRecord.self, .get, "\(HubspotEndpoints.objects)/contacts/\(URLEncoding.escape(email))",
                                     query: [("idProperty", "email"), ("properties", CrmRecordType.contacts.properties.joined(separator: ","))])
        }
        lookups[email] = nil
        let person = try await describe(email, record)
        people[email] = person
        return person
    }

    private static func key(_ email: String) -> String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    private func findContact(_ email: String) async throws -> HubspotRecord? {
        try await search("contacts", Search(
            filterGroups: [.init(filters: [.init(propertyName: "email", operator: "EQ", value: email)])],
            properties: CrmRecordType.contacts.properties, limit: 1)).first
    }

    private func describe(_ email: String, _ record: HubspotRecord?) async throws -> CrmPerson {
        guard let record else { return CrmPerson(email: email, companies: [], deals: []) }
        guard let portal = connection?.portalID else { throw HubspotError.notConnected }
        async let owner = ownerName(record.text("hubspot_owner_id"))
        async let companyIDs = associated(record.id, .companies)
        async let dealIDs = associated(record.id, .deals)
        let (companyList, dealList) = try await (companyIDs, dealIDs)
        async let companies = read(.companies, companyList)
        async let deals = read(.deals, dealList)
        let labels = dealList.isEmpty ? [:] : try await stageLabels()
        return try await CrmPerson(
            email: email, contact: CrmMapping.contact(record, portal: portal, owner: owner),
            companies: companies.map { CrmMapping.company($0, portal: portal) },
            deals: CrmMapping.sorted(deals.map { CrmMapping.deal($0, portal: portal, stages: labels) }))
    }

    private func associated(_ contact: String, _ type: CrmRecordType) async throws -> [String] {
        struct Link: Decodable, Sendable {
            var id: String
            enum CodingKeys: String, CodingKey { case toObjectId }
            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                id = try (try? values.decode(Int64.self, forKey: .toObjectId)).map(String.init) ?? values.decode(String.self, forKey: .toObjectId)
            }
        }
        return try await fetch(Results<Link>.self, .get, "\(HubspotEndpoints.objects)/contacts/\(contact)/associations/\(type.rawValue)",
                               query: [("limit", "20")]).results?.map(\.id) ?? []
    }

    private func stageLabels() async throws -> [String: String] {
        if let known = stages[""] { return known }
        let labels = CrmMapping.stageLabels(try await fetch(Results<Pipeline>.self, .get, "\(HubspotEndpoints.pipelines)/deals").results ?? [])
        stages[""] = labels
        return labels
    }

    private struct Owner: Decodable, Sendable { var id: String?, firstName: String?, lastName: String?, email: String? }

    private func ownerName(_ id: String?) async -> String? {
        guard let id else { return nil }
        if let known = ownerNames[id] { return known }
        do {
            let owner = try await fetch(Owner.self, .get, "\(HubspotEndpoints.owners)/\(URLEncoding.escape(id))")
            let name = [owner.firstName, owner.lastName].compactMap(CrmMapping.text).joined(separator: " ")
            let known = name.isEmpty ? CrmMapping.text(owner.email) : name
            ownerNames[id] = .some(known)
            return known
        } catch HubspotError.api(let status, _, _) where status < 500 && status != 429 {
            // An owner who left, or no owners scope: the panel just leaves it out.
            ownerNames[id] = .some(nil)
            return nil
        } catch {
            return nil
        }
    }

    // MARK: - Messages

    /// The message's status in HubSpot: the email record it's there as (however it got there) with what it's
    /// associated with, or, when it isn't there, what it would be logged to.
    public func messageStatus(_ message: LoggableMessage) async throws -> CrmMessageStatus {
        async let suggestions = suggest(([message.from] + message.to + message.cc).map(\.email))
        if let id = try await findLogged(message) {
            if let logged = try await readLogged(id) { return CrmMessageStatus(logged: logged) }
            // Deleted in HubSpot: forgotten here too, so it can be logged again.
            try await logged.rememberLoggedEmail(message.key, nil)
        }
        return await CrmMessageStatus(suggestions: suggestions)
    }

    /// Whether the message is in HubSpot, however it got there. Cheaper than `messageStatus`: at most one request, and
    /// none for a message already known.
    public func isLogged(_ message: LoggableMessage) async throws -> Bool { try await findLogged(message) != nil }

    /// Logs a message, once: logging it again only changes its associations.
    ///
    /// A failed lookup or a failed change of associations is an error and not a reason to create the record: otherwise HubSpot would get a second copy of the message.
    public func log(_ message: LoggableMessage, to records: [CrmRecord.Key]) async throws -> CrmLogged {
        let wanted = CrmMapping.unique(records) { $0 }
        // A miss remembered earlier may be out of date: the previous attempt could have reached HubSpot.
        if let existing = try await findLogged(message, trustingMisses: false),
           let updated = try await setAssociations(existing, wanted) { return updated }

        struct Association: Encodable {
            struct Kind: Encodable { var associationCategory = "HUBSPOT_DEFINED"; var associationTypeId: Int }
            var to: RecordID
            var types: [Kind]
        }
        struct New: Encodable { var properties: [String: String], associations: [Association] }
        let created = try await fetch(RecordID.self, .post, "\(HubspotEndpoints.objects)/emails", body: New(
            properties: CrmMapping.emailProperties(message, ownerID: await ownerID()),
            associations: wanted.map { Association(to: .init(id: $0.id), types: [.init(associationTypeId: $0.type.emailAssociationType)]) }))
        // The record exists from here on: a failure to remember or to describe it must not look like a failure to log.
        do { try await logged.rememberLoggedEmail(message.key, created.id) } catch { HubspotLog.failure("logged message not remembered: \(type(of: error))") }
        misses[message.key] = nil
        return result(created.id, (try? await describe(wanted)) ?? wanted.map { CrmRecord(type: $0.type, recordID: $0.id, label: "…") })
    }

    /// Records matching what's typed in the picker, a few of each kind.
    public func searchRecords(_ query: String, types: [CrmRecordType] = CrmRecordType.allCases) async throws -> [CrmRecord] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return try await each(types) { type in
            try await self.search(type.rawValue, Search(query: String(query.prefix(100)), properties: type.properties, limit: 6))
                .map { CrmMapping.record(type, $0) }
        }.flatMap { $0 }
    }

    /// What a message to these people should be associated with, the way HubSpot does it: their contacts, the
    /// companies of those contacts and their open deals. Your own colleagues and company are left out.
    public func suggest(_ emails: [String]) async -> [CrmRecord] {
        let own = OwnDomains(emails: [mailbox])
        var seen: Set<String> = [mailbox]
        let others = emails.map(Self.key).filter { !$0.isEmpty && seen.insert($0).inserted && !own.contains(OwnDomains.domain(of: $0)) }
        let found = (try? await each(Array(others.prefix(8))) { try? await self.person($0) }) ?? []
        var records: [CrmRecord] = []
        for case let person? in found {
            guard let contact = person.contact else { continue }
            records.append(CrmRecord(type: .contacts, recordID: contact.id, label: contact.name, description: contact.email))
            records += person.companies.filter { !own.contains($0.domain) }
                .map { CrmRecord(type: .companies, recordID: $0.id, label: $0.name, description: $0.domain) }
            records += person.deals.filter { !$0.closed }
                .map { CrmRecord(type: .deals, recordID: $0.id, label: $0.name, description: $0.stage) }
        }
        return CrmMapping.unique(records, by: \.id)
    }

    /// HubSpot keeps the time it was sent; a server's clock or a slow relay moves it a little.
    private static let findWindow: Int64 = 10 * 60_000

    /// The email record for a message, however it got into HubSpot: logged here, by HubSpot's own inbox, its
    /// extension, a BCC or a colleague. Found by the time it was sent, its subject and sender, then remembered.
    private func findLogged(_ message: LoggableMessage, trustingMisses: Bool = true) async throws -> String? {
        if let known = try await logged.loggedEmail(message.key) { return known }
        if trustingMisses, misses[message.key] != nil { return nil }
        let at = CrmMapping.milliseconds(message.date)
        let found = try await search("emails", Search(
            filterGroups: [.init(filters: [.init(propertyName: "hs_timestamp", operator: "BETWEEN", value: String(at - Self.findWindow),
                                                 highValue: String(at + Self.findWindow))])],
            properties: ["hs_email_subject", "hs_timestamp", "hs_email_headers"], limit: 100))
        func distance(_ record: HubspotRecord) -> TimeInterval {
            abs((CrmMapping.date(record.text("hs_timestamp")) ?? .distantPast).timeIntervalSince(message.date))
        }
        guard let match = found.filter({ CrmMapping.sameSubject($0.text("hs_email_subject"), message.subject)
            && CrmMapping.sentBy($0.text("hs_email_headers"), message.from.email) }).min(by: { distance($0) < distance($1) }) else {
            misses[message.key] = true
            return nil
        }
        try await logged.rememberLoggedEmail(message.key, match.id)
        return match.id
    }

    /// What a logged email is associated with now; nil when it's gone from HubSpot.
    private func readLogged(_ emailID: String) async throws -> CrmLogged? {
        struct Email: Decodable, Sendable { var associations: [String: Results<RecordID>]? }
        do {
            let email = try await fetch(Email.self, .get, "\(HubspotEndpoints.objects)/emails/\(URLEncoding.escape(emailID))",
                                        query: [("associations", "contacts,companies,deals")])
            let linked = CrmRecordType.allCases.flatMap { type in
                (email.associations?[type.rawValue]?.results ?? []).map { CrmRecord.Key(type, $0.id) }
            }
            return result(emailID, try await describe(CrmMapping.unique(linked) { $0 }))
        } catch HubspotError.api(status: 404, _, _) {
            return nil
        }
    }

    /// Makes a logged email's associations these, adding and removing what changed.
    private func setAssociations(_ emailID: String, _ wanted: [CrmRecord.Key]) async throws -> CrmLogged? {
        guard let current = try await readLogged(emailID) else { return nil }
        let (add, remove) = CrmMapping.difference(from: current.records.map(\.id), to: wanted)
        let path = "\(HubspotEndpoints.objects)/emails/\(URLEncoding.escape(emailID))/associations"
        let changes: [(HubspotClient.Method, String)] =
            add.map { (.put, "\(path)/default/\($0.type.rawValue)/\(URLEncoding.escape($0.id))") }
            + remove.map { (.delete, "\(path)/\($0.type.rawValue)/\(URLEncoding.escape($0.id))") }
        _ = try await each(changes) { try await self.send($0.0, $0.1) }
        return try await readLogged(emailID)
    }

    /// Names for records known only by type and id. A record deleted in HubSpot since drops out.
    private func describe(_ records: [CrmRecord.Key]) async throws -> [CrmRecord] {
        let read = try await each(CrmRecordType.allCases) { type in
            try await self.read(type, records.filter { $0.type == type }.map(\.id)).map { CrmMapping.record(type, $0) }
        }.flatMap { $0 }
        let found = Dictionary(read.map { ($0.id, $0) }) { first, _ in first }
        return records.compactMap { found[$0] }
    }

    /// The people and companies you're dealing with first, colleagues and your own company after.
    private func result(_ emailID: String, _ records: [CrmRecord]) -> CrmLogged {
        let ordered = OwnDomains(emails: [mailbox]).othersFirst(records) { record in
            switch record.type {
            case .contacts: OwnDomains.domain(of: record.description)
            case .companies: record.description
            case .deals: nil
            }
        }
        let main = ordered.first { $0.type == .contacts } ?? ordered.first
        let url = main.flatMap { main in connection.map { CrmMapping.recordURL(portal: $0.portalID, type: main.type, id: main.recordID) } }
        return CrmLogged(emailID: emailID, records: ordered, url: url)
    }

    /// The connected HubSpot user's owner id, so a logged email shows who sent it.
    private func ownerID() async -> String? {
        guard let user = connection?.user else { return nil }
        if let known = ownerIDs[user] { return known }
        guard let found = try? await fetch(Results<Owner>.self, .get, HubspotEndpoints.owners, query: [("email", user), ("limit", "1")]) else { return nil }
        let id = found.results?.first?.id
        ownerIDs[user] = .some(id)
        return id
    }

    /// Runs `work` for all items at once; the results are in the order of the items.
    private nonisolated func each<Item: Sendable, T: Sendable>(_ items: [Item], _ work: @escaping @Sendable (Item) async throws -> T) async throws -> [T] {
        try await withThrowingTaskGroup(of: (Int, T).self) { group in
            for (index, item) in items.enumerated() { group.addTask { (index, try await work(item)) } }
            var results = [T?](repeating: nil, count: items.count)
            for try await (index, value) in group { results[index] = value }
            return results.compactMap { $0 }
        }
    }
}

/// A small in-memory cache with a lifetime and a size limit.
struct Memo<Value: Sendable>: Sendable {
    let lifetime: TimeInterval
    var limit = 500
    let now: @Sendable () -> Date
    private var entries: [String: (at: Date, value: Value)] = [:]

    init(lifetime: TimeInterval, now: @escaping @Sendable () -> Date) { self.lifetime = lifetime; self.now = now }

    subscript(key: String) -> Value? {
        get { entries[key].flatMap { now().timeIntervalSince($0.at) > lifetime ? nil : $0.value } }
        set {
            entries[key] = newValue.map { (now(), $0) }
            if entries.count > limit, let oldest = entries.min(by: { $0.value.at < $1.value.at })?.key { entries[oldest] = nil }
        }
    }

    mutating func removeAll() { entries = [:] }
}
