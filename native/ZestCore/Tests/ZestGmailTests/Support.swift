import ZestAuth
import ZestCore
import Foundation
import Synchronization
@testable import ZestGmail

/// A stub transport: a handler supplies the responses, all requests are recorded.
final class StubTransport: HTTPTransport {
    struct Reply: Sendable {
        var status: Int = 200
        var body: Data = Data()
        var headers: [String: String] = ["Content-Type": "application/json"]

        static func json(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, body: Data(text.utf8),
                  headers: ["Content-Type": "application/json"].merging(headers) { $1 })
        }
    }

    typealias Handler = @Sendable (URLRequest) async throws -> Reply
    private let handler: Handler
    private let log = Mutex<[URLRequest]>([])

    init(_ handler: @escaping Handler) { self.handler = handler }

    var requests: [URLRequest] { log.withLock { $0 } }

    func requests(to prefix: String) -> [URLRequest] {
        requests.filter { $0.url?.absoluteString.hasPrefix(prefix) == true }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        log.withLock { $0.append(request) }
        let reply = try await handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: reply.headers)!
        return (reply.body, response)
    }
}

/// A counter/log that is safe for parallel tasks.
final class Recorder<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    func append(_ value: Value) { values.withLock { $0.append(value) } }
    var all: [Value] { values.withLock { $0 } }
    var count: Int { values.withLock { $0.count } }
}

extension URLRequest {
    /// Fields of an application/x-www-form-urlencoded body.
    var formFields: [String: String] {
        guard let body = httpBody, let text = String(data: body, encoding: .utf8) else { return [:] }
        var components = URLComponents()
        components.percentEncodedQuery = text
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
    }

    var queryPairs: [(String, String)] {
        URLComponents(url: url!, resolvingAgainstBaseURL: false)?.queryItems?.map { ($0.name, $0.value ?? "") } ?? []
    }

    func query(_ name: String) -> [String] { queryPairs.filter { $0.0 == name }.map(\.1) }

    var path: String { url?.path ?? "" }

    /// The JSON body as text: the encoder sorts keys, so it can be compared whole.
    var bodyText: String { httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "" }
    /// "POST messages/send": the method and the path relative to users/me.
    var call: String { "\(httpMethod ?? "") \(path.replacingOccurrences(of: "/gmail/v1/users/me/", with: ""))" }
    var bearer: String? { value(forHTTPHeaderField: "Authorization") }
}

let tokenURL = "https://oauth2.googleapis.com/token"
let revokeURL = "https://oauth2.googleapis.com/revoke"
let gmailURL = "https://gmail.googleapis.com/gmail/v1/users/me/"

let testConfig = GoogleOAuthConfig(clientID: "123-abc.apps.googleusercontent.com", clientSecret: "GOCSPX-test")

let ownerEmail = "owner@example.com"

/// Most tests need one mailbox.
extension InMemoryTokenStore {
    func load() throws -> StoredTokens? { try load(email: ownerEmail) }
    func delete() throws { try delete(email: ownerEmail) }
}

func validTokens(access: String = "old-access", email: String = ownerEmail, refresh: String = "1//refresh") -> StoredTokens {
    StoredTokens(email: email, refreshToken: refresh, accessToken: access,
                 expiresAt: Date().addingTimeInterval(3600))
}

func expiredTokens(email: String = ownerEmail, refresh: String = "1//refresh") -> StoredTokens {
    StoredTokens(email: email, refreshToken: refresh, accessToken: "stale",
                 expiresAt: Date().addingTimeInterval(-10))
}

func makeBackend(transport: StubTransport, store: InMemoryTokenStore,
                 sleeps: Recorder<TimeInterval> = Recorder()) throws -> GmailBackend {
    let client = OAuthClient(config: testConfig, transport: transport)
    let provider = TokenProvider(client: client, store: store, email: ownerEmail, initial: try store.load())
    return GmailBackend(tokens: provider, transport: transport, sleep: { sleeps.append($0) })
}

func makeBackend(sleeps: Recorder<TimeInterval> = Recorder(), _ handler: @escaping StubTransport.Handler) throws
    -> (GmailBackend, StubTransport) {
    let transport = StubTransport(handler)
    return (try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()), sleeps: sleeps), transport)
}

let notFoundReply = StubTransport.Reply.json(
    #"{"error":{"code":404,"message":"Requested entity was not found.","errors":[{"message":"Requested entity was not found.","domain":"global","reason":"notFound"}],"status":"NOT_FOUND"}}"#,
    status: 404)

func ids(_ values: String...) -> [RemoteMessageID] { values.map { RemoteMessageID($0) } }

func refreshReply(_ token: String = "new-access") -> StubTransport.Reply {
    .json(#"{"access_token":"\#(token)","expires_in":3599,"scope":"https://www.googleapis.com/auth/gmail.modify","token_type":"Bearer"}"#)
}
