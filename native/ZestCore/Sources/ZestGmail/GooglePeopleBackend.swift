import Foundation
import ZestAuth
import ZestCore

/// `ContactsBackend` on top of the Google People API v1. Shares the account's tokens with `GmailBackend`.
///
/// Two lists: the user's contacts (`people.connections.list`) and "Other contacts", which Google collects from the
/// correspondence (`otherContacts.list`). Each has a permission and a sync token of its own. A sync token lives for seven
/// days after the full read; then the answer is EXPIRED_SYNC_TOKEN and everything has to be read again.
public final class GooglePeopleBackend: ContactsBackend {
    static let maxRetries = 3
    /// The largest page the API gives.
    static let pageSize = 1000

    public let lists: [ContactList] = [.saved, .other]
    private let tokens: TokenProvider
    private let transport: any HTTPTransport
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    init(tokens: TokenProvider, transport: any HTTPTransport,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.tokens = tokens
        self.transport = transport
        self.sleep = sleep
    }

    public func changes(in list: ContactList, since cursor: SyncCursor?) async throws -> ContactChanges {
        // Every parameter except the tokens must be the same in all requests of a synchronization, also the later ones.
        let path: String, mask: String
        switch list {
        case .saved: (path, mask) = ("people/me/connections", "personFields")
        case .other: (path, mask) = ("otherContacts", "readMask")
        }
        var base = [(mask, "names,emailAddresses,metadata"), ("pageSize", String(Self.pageSize)), ("requestSyncToken", "true")]
        if let cursor { base.append(("syncToken", String(decoding: cursor.rawValue, as: UTF8.self))) }
        var changes = ContactChanges()
        var page: String?
        repeat {
            let answer: GooglePeopleList
            do {
                answer = try await get(path, query: base + (page.map { [("pageToken", $0)] } ?? []))
            } catch is ExpiredSyncToken {
                return .reset
            }
            for person in answer.connections ?? answer.otherContacts ?? [] { Self.add(person, to: &changes) }
            page = answer.nextPageToken
            if let token = answer.nextSyncToken { changes.nextCursor = SyncCursor(rawValue: Data(token.utf8)) }
        } while page != nil
        return changes
    }

    private static func add(_ person: GooglePerson, to changes: inout ContactChanges) {
        guard let name = person.resourceName else { return }
        let id = RemoteContactID(name)
        // The name of a resource can change; the old one is then gone.
        changes.removals += (person.metadata?.previousResourceNames ?? []).filter { $0 != name }.map { RemoteContactID($0) }
        let emails = GooglePerson.primaryFirst(person.emailAddresses).compactMap(\.value).filter { $0.contains("@") }
        // Without an address there is nothing to do with a person here; maybe there was one before.
        if person.metadata?.deleted == true || emails.isEmpty {
            changes.removals.append(id)
        } else {
            changes.upserts.append(RemoteContact(id: id, name: person.name, emails: emails))
        }
    }

    // MARK: - HTTP

    private struct ExpiredSyncToken: Error {}

    private func get<T: Decodable>(_ path: String, query: [(String, String)]) async throws -> T {
        let data = try await send(URLEncoding.url(GoogleEndpoints.people + path, query: query))
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            GmailLog.failure("can't read \(T.self): \((error as? DecodingError).map(GmailLog.describe) ?? GmailLog.name(error))")
            throw BackendError.server(status: 200, message: "Unexpected response from Google Contacts")
        }
    }

    /// 401 → one token refresh and a retry; rate limits and 5xx → a retry with backoff.
    private func send(_ url: URL) async throws -> Data {
        var token = try await tokens.accessToken()
        var refreshed = false, attempt = 0
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let data: Data, response: HTTPURLResponse
            do { (data, response) = try await transport.send(request) } catch { throw mapTransportError(error) }
            let status = response.statusCode
            if (200..<300).contains(status) { return data }
            let envelope = try? JSONDecoder().decode(GmailErrorEnvelope.self, from: data)
            let message = envelope?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: status)
            let reasons = Set(((envelope?.error?.errors ?? []).map(\.reason) + (envelope?.error?.details ?? []).map(\.reason)).compactMap { $0 })
            // The reference documents only the reason, a guide of the same API checks for status 410.
            if reasons.contains("EXPIRED_SYNC_TOKEN") || status == 410 { throw ExpiredSyncToken() }

            switch status {
            case 401:
                if refreshed { throw BackendError.authenticationRequired }
                refreshed = true
                token = try await tokens.tokenRejected(token)
            case 403 where !reasons.isDisjoint(with: ["insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT"]):
                throw PeopleError.accessNotGranted
            case 403 where !reasons.isDisjoint(with: ["accessNotConfigured", "SERVICE_DISABLED"]):
                throw PeopleError.serviceUnavailable(message)
            case 404:
                throw BackendError.notFound
            case _ where status == 429 || (status == 403 && envelope?.isRateLimit == true) || [500, 502, 503, 504].contains(status):
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                guard attempt < Self.maxRetries, (retryAfter ?? 0) <= GmailBackend.maxRetryWait else {
                    if status >= 500 { throw BackendError.server(status: status, message: message) }
                    throw BackendError.rateLimited(retryAfter: retryAfter)
                }
                let pause = retryAfter ?? pow(2, Double(attempt)) + Double.random(in: 0..<1)
                attempt += 1
                try await sleep(pause)
            default:
                throw BackendError.server(status: status, message: message)
            }
        }
    }
}

/// The account's own card, `people.get` of `people/me`: https://developers.google.com/people/api/rest/v1/people/get
extension GooglePeopleBackend: ProfileBackend {
    /// Sessions from before the app asked for the `profile` scope may be refused, or get an answer without the fields: both
    /// are nil. A session that has really ended is reported by the parts that cannot do without it.
    public func profile() async throws -> RemoteProfile? {
        let person: GooglePerson
        do {
            person = try await get("people/me", query: [("personFields", "names,photos")])
        } catch PeopleError.accessNotGranted, PeopleError.serviceUnavailable, BackendError.authenticationRequired,
                BackendError.server(status: 403, message: _) {
            return nil
        }
        // Every account has a name and at least a generated picture, so without both the answer says nothing.
        guard person.names?.isEmpty == false || person.photos?.isEmpty == false else { return nil }
        let photo = GooglePerson.primaryFirst(person.photos).first { $0.default != true && $0.url?.hasPrefix("https://") == true }
        return RemoteProfile(name: person.name, photoURL: photo?.url.flatMap(URL.init(string:)))
    }
}

// MARK: - Wire format

struct GooglePeopleList: Decodable, Sendable {
    var connections: [GooglePerson]?
    var otherContacts: [GooglePerson]?
    var nextPageToken: String?
    var nextSyncToken: String?
}

/// https://developers.google.com/people/api/rest/v1/people
struct GooglePerson: Decodable, Sendable {
    struct FieldMetadata: Decodable, Sendable { var primary: Bool? }
    struct Name: Decodable, Sendable, GooglePersonField { var displayName: String?; var unstructuredName: String?; var metadata: FieldMetadata? }
    struct Email: Decodable, Sendable, GooglePersonField { var value: String?; var metadata: FieldMetadata? }
    /// `default`: a picture Google has generated, not one the person has chosen.
    struct Photo: Decodable, Sendable, GooglePersonField { var url: String?; var `default`: Bool?; var metadata: FieldMetadata? }
    struct Metadata: Decodable, Sendable { var deleted: Bool?; var previousResourceNames: [String]? }
    var resourceName: String?
    var metadata: Metadata?
    var names: [Name]?
    var emailAddresses: [Email]?
    var photos: [Photo]?

    var name: String? { Self.primaryFirst(names).compactMap { $0.displayName ?? $0.unstructuredName }.first { !$0.isEmpty } }

    static func primaryFirst<Field: GooglePersonField>(_ fields: [Field]?) -> [Field] {
        let fields = fields ?? []
        return fields.filter { $0.metadata?.primary == true } + fields.filter { $0.metadata?.primary != true }
    }
}

protocol GooglePersonField { var metadata: GooglePerson.FieldMetadata? { get } }
