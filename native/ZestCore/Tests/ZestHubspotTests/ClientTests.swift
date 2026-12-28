import Foundation
import Synchronization
import Testing
import ZestAuth
@testable import ZestHubspot

/// Answers in order; records the requests.
final class Script: HTTPTransport {
    typealias Answer = (status: Int, body: String, headers: [String: String])
    private let state: Mutex<(answers: [Answer], requests: [URLRequest])>
    init(_ answers: [Answer]) { state = Mutex((answers, [])) }
    var requests: [URLRequest] { state.withLock { $0.requests } }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let answer = try state.withLock { state in
            state.requests.append(request)
            guard !state.answers.isEmpty else { throw URLError(.resourceUnavailable) }
            return state.answers.removeFirst()
        }
        return (Data(answer.body.utf8), HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!)
    }
}

let start = Date(timeIntervalSince1970: 1_800_000_000)

func connection(expiresIn: TimeInterval = 1800, needsReconnect: Bool = false, scopes: [String]? = HubspotConfig.scopes) -> HubspotConnection {
    HubspotConnection(accessToken: "old", refreshToken: "refresh", expiresAt: start.addingTimeInterval(expiresIn), portalID: 123,
                      user: "me@x.example", needsReconnect: needsReconnect, scopes: scopes)
}

struct ClientTests {
    final class Calls: Sendable { let renewals = Mutex(0), sleeps = Mutex<[TimeInterval]>([]) }

    private func setup(_ answers: [Script.Answer], _ stored: HubspotConnection? = connection()) -> (HubspotClient, Script, Calls) {
        let script = Script(answers), calls = Calls()
        let client = HubspotClient(transport: script, load: { stored }, renew: { previous in
            calls.renewals.withLock { $0 += 1 }
            var fresh = previous
            fresh.accessToken = "new"
            return fresh
        }, now: { start }, sleep: { seconds in calls.sleeps.withLock { $0.append(seconds) } })
        return (client, script, calls)
    }

    private func tokens(_ script: Script) -> [String?] { script.requests.map { $0.value(forHTTPHeaderField: "Authorization") } }

    @Test func authorizeURL() throws {
        let url = HubspotAuthorizer.url(clientID: "client", redirectURI: "http://localhost:47813/api/hubspot/callback", state: "xyz")
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(url.absoluteString.hasPrefix("https://app.hubspot.com/oauth/authorize?"))
        #expect(items.first { $0.name == "redirect_uri" }?.value == "http://localhost:47813/api/hubspot/callback")
        #expect(items.first { $0.name == "state" }?.value == "xyz")
        #expect(items.first { $0.name == "scope" }?.value == HubspotConfig.scopes.joined(separator: " "))
    }

    /// The config of the HubSpot app lists the scopes and the redirect address: hubspot/ in the root of the repository.
    @Test func matchesTheHubspotApp() throws {
        struct App: Decodable {
            struct Config: Decodable { struct Auth: Decodable { var redirectUrls: [String]; var requiredScopes: [String] }; var auth: Auth }
            var config: Config
        }
        // native/ZestCore/Tests/ZestHubspotTests/ClientTests.swift
        let root = (1...5).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let url = root.appending(path: "hubspot/src/app/app-hsmeta.json")
        let app = try JSONDecoder().decode(App.self, from: Data(contentsOf: url))
        #expect(app.config.auth.requiredScopes.sorted() == HubspotConfig.scopes.sorted())
        let redirect = HubspotConfig.redirect
        #expect(app.config.auth.redirectUrls.contains("http://localhost:\(redirect.port)\(redirect.path)"))
    }

    @Test func tokensFromResponse() throws {
        let kept = try HubspotTokenResponse(access_token: "a", expires_in: 1800).tokens(previousRefresh: "kept", now: start)
        #expect(kept == .init(access: "a", refresh: "kept", expiresAt: start.addingTimeInterval(1800)))
        #expect(throws: HubspotError.self) { try HubspotTokenResponse(access_token: "a").tokens(now: start) }
        #expect(throws: HubspotError.self) { try HubspotTokenResponse(refresh_token: "r").tokens(now: start) }
    }

    @Test func refusedGrant() {
        #expect(HubspotTokenResponse(status: "BAD_REFRESH_TOKEN").isRefusedGrant(status: 400))
        #expect(HubspotTokenResponse(error: "invalid_grant").isRefusedGrant(status: 400))
        #expect(HubspotTokenResponse().isRefusedGrant(status: 401))
        #expect(!HubspotTokenResponse(error: "invalid_grant").isRefusedGrant(status: 500))
        #expect(!HubspotTokenResponse(error: "invalid_request").isRefusedGrant(status: 400))
    }

    @Test func missingScopes() {
        #expect(connection(scopes: ["oauth", "a"]).missingScopes(["oauth", "a", "b"]) == ["b"])
        #expect(connection(scopes: nil).missingScopes(["oauth"]) == ["oauth"])
    }

    @Test func sendsTheToken() async throws {
        let (client, script, calls) = setup([(200, #"{"results":[]}"#, [:])])
        #expect(try await client.send(.post, "/crm/objects/2026-09/x", query: [("a", "1")], body: Data("{}".utf8)) == Data(#"{"results":[]}"#.utf8))
        #expect(script.requests.first?.url?.absoluteString == "https://api.hubapi.com/crm/objects/2026-09/x?a=1")
        #expect(tokens(script) == ["Bearer old"] && calls.renewals.withLock { $0 } == 0)
    }

    @Test func renewsBeforeExpiry() async throws {
        let (client, script, calls) = setup([(200, "{}", [:])], connection(expiresIn: HubspotClient.early - 1))
        try await client.send(.get, "/x")
        #expect(tokens(script) == ["Bearer new"] && calls.renewals.withLock { $0 } == 1)
    }

    @Test func renewsOnceOn401() async throws {
        let (client, script, _) = setup([(401, "{}", [:]), (200, "{}", [:])])
        try await client.send(.get, "/x")
        #expect(tokens(script) == ["Bearer old", "Bearer new"])
        let (refused, _, _) = setup([(401, "{}", [:]), (401, "{}", [:])])
        await #expect(throws: HubspotError.needsReconnect) { try await refused.send(.get, "/x") }
    }

    @Test func waitsOutRateLimits() async throws {
        let (client, _, calls) = setup([(429, "{}", ["Retry-After": "2"]), (200, "{}", [:])])
        try await client.send(.get, "/x")
        #expect(calls.sleeps.withLock { $0 } == [2])
        let (busy, _, waits) = setup([(429, "{}", [:]), (429, "{}", ["Retry-After": "600"]), (429, #"{"message":"Too many"}"#, [:])])
        await #expect(throws: HubspotError.api(status: 429, message: "Too many")) { try await busy.send(.get, "/x") }
        #expect(waits.sleeps.withLock { $0 } == [1, 10])
    }

    @Test func passesErrorsOn() async throws {
        let (client, _, _) = setup([(400, #"{"message":"Bad filter","category":"VALIDATION_ERROR"}"#, [:])])
        await #expect(throws: HubspotError.api(status: 400, message: "Bad filter", category: "VALIDATION_ERROR")) { try await client.send(.get, "/x") }
        await #expect(throws: HubspotError.notConnected) { try await setup([], nil).0.send(.get, "/x") }
        await #expect(throws: HubspotError.needsReconnect) { try await setup([], connection(needsReconnect: true)).0.send(.get, "/x") }
    }

    @Test(arguments: ["https://attacker.example/steal", "//attacker.example/steal", "@attacker.example/", ".attacker.example/"])
    func tokenGoesOnlyToHubspot(_ path: String) async {
        let (client, script, _) = setup([])
        await #expect(throws: HubspotError.self) { try await client.send(.get, path) }
        #expect(script.requests.isEmpty)
    }

    @Test func logHasNoAddresses() {
        #expect(HubspotLog.redacted("/crm/objects/2026-09/contacts/ada%40x.example") == "/crm/objects/2026-09/contacts/…")
    }
}
