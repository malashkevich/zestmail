import ZestCore
import Foundation
import Testing
@testable import ZestGmail

@Suite struct TokenProviderTests {
    @Test func validTokenNeedsNoRefresh() async throws {
        let transport = StubTransport { _ in Issue.record("unexpected request"); return .init() }
        let store = InMemoryTokenStore(validTokens())
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport),
                                     store: store, email: ownerEmail)
        #expect(try await provider.accessToken() == "old-access")
        #expect(transport.requests.isEmpty)
    }

    @Test func refreshesBeforeExpiryAndPersists() async throws {
        let transport = StubTransport { _ in refreshReply() }
        var tokens = validTokens()
        tokens.expiresAt = Date().addingTimeInterval(60) // less than the 120 s margin
        let store = InMemoryTokenStore(tokens)
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport),
                                     store: store, email: ownerEmail, initial: tokens)
        #expect(try await provider.accessToken() == "new-access")
        let saved = try #require(try store.load())
        #expect(saved.accessToken == "new-access")
        #expect(saved.refreshToken == "1//refresh") // Google did not send a new one, the old one stays
        #expect(saved.expiresAt! > Date().addingTimeInterval(3000))
    }

    @Test func concurrentCallersShareOneRefresh() async throws {
        let refreshes = Recorder<Int>()
        let transport = StubTransport { request in
            #expect(request.url?.absoluteString == tokenURL)
            refreshes.append(1)
            try await Task.sleep(for: .milliseconds(100))
            return refreshReply()
        }
        let store = InMemoryTokenStore(expiredTokens())
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport),
                                     store: store, email: ownerEmail)
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<20 { group.addTask { try await provider.accessToken() } }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(results.count == 20)
        #expect(Set(results) == ["new-access"])
        #expect(refreshes.count == 1)
    }

    @Test func concurrentRejectionsShareOneRefresh() async throws {
        let refreshes = Recorder<Int>()
        let transport = StubTransport { _ in
            refreshes.append(1)
            try await Task.sleep(for: .milliseconds(50))
            return refreshReply()
        }
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport),
                                     store: InMemoryTokenStore(validTokens()), email: ownerEmail)
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<10 { group.addTask { try await provider.tokenRejected("old-access") } }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(Set(results) == ["new-access"])
        #expect(refreshes.count == 1)
        // A latecomer with the same rejected token gets the already refreshed one without a new request
        #expect(try await provider.tokenRejected("old-access") == "new-access")
        #expect(refreshes.count == 1)
    }

    @Test func invalidGrantClearsTokens() async throws {
        let transport = StubTransport { _ in
            .json(#"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#, status: 400)
        }
        let store = InMemoryTokenStore(expiredTokens())
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport),
                                     store: store, email: ownerEmail)
        await #expect(throws: BackendError.authenticationRequired) { _ = try await provider.accessToken() }
        #expect(try store.load() == nil)
        // No network from here on: there are no tokens
        await #expect(throws: BackendError.authenticationRequired) { _ = try await provider.accessToken() }
        #expect(transport.requests.count == 1)
    }

    @Test func otherRefreshFailuresKeepTokens() async throws {
        let transport = StubTransport { _ in throw URLError(.notConnectedToInternet) }
        let store = InMemoryTokenStore(expiredTokens())
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport),
                                     store: store, email: ownerEmail)
        await #expect(throws: BackendError.offline) { _ = try await provider.accessToken() }
        #expect(try store.load() != nil)
    }

    @Test func inMemoryStoreRoundTrip() throws {
        let store = InMemoryTokenStore()
        #expect(try store.load() == nil)
        try store.save(validTokens())
        #expect(try store.load()?.email == "owner@example.com")
        try store.delete()
        #expect(try store.load() == nil)
    }

    @Test func storeKeepsMailboxesApart() throws {
        let store = InMemoryTokenStore()
        try store.save(validTokens(email: "Work@Example.com", refresh: "1//work"))
        try store.save(validTokens(email: "home@example.com", refresh: "1//home"))
        #expect(try store.emails().sorted() == ["home@example.com", "work@example.com"])
        #expect(try store.load(email: "WORK@example.com")?.refreshToken == "1//work")
        try store.delete(email: "work@example.com")
        #expect(try store.emails() == ["home@example.com"])
        #expect(try store.load(email: "home@example.com")?.refreshToken == "1//home")
    }

    @Test func refreshTouchesOnlyItsMailbox() async throws {
        let work = expiredTokens(email: "work@example.com", refresh: "1//work")
        let home = expiredTokens(email: "home@example.com", refresh: "1//home")
        let store = InMemoryTokenStore(work, home)
        let transport = StubTransport { request in
            #expect(request.formFields["refresh_token"] == "1//work")
            return refreshReply()
        }
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport),
                                     store: store, email: work.email, initial: work)
        #expect(try await provider.accessToken() == "new-access")
        #expect(try store.load(email: work.email)?.accessToken == "new-access")
        #expect(try store.load(email: home.email) == home)
    }

    @Test func revokedMailboxLeavesTheOtherConnected() async throws {
        let work = expiredTokens(email: "work@example.com", refresh: "1//work")
        let home = expiredTokens(email: "home@example.com", refresh: "1//home")
        let store = InMemoryTokenStore(work, home)
        let transport = StubTransport { _ in .json(#"{"error":"invalid_grant"}"#, status: 400) }
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport),
                                     store: store, email: work.email, initial: work)
        await #expect(throws: BackendError.authenticationRequired) { _ = try await provider.accessToken() }
        #expect(try store.load(email: work.email) == nil)
        #expect(try store.load(email: home.email) == home)
    }
}
