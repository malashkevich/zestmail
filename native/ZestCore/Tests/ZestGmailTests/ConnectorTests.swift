import ZestAuth
import ZestCore
import Foundation
import Synchronization
import Testing
@testable import ZestGmail

/// Real HTTP requests to 127.0.0.1, just like the browser after signing in.
private let localSession = URLSession(configuration: .ephemeral)

private func get(_ url: URL) async throws -> (Int, String) {
    var request = URLRequest(url: url)
    request.timeoutInterval = 5
    let (data, response) = try await localSession.data(for: request)
    return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
}

private struct AuthorizeRequest: Sendable {
    var redirectURI: String
    var state: String
    var challenge: String

    init(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        redirectURI = value("redirect_uri"); state = value("state"); challenge = value("code_challenge")
    }

    func callback(_ query: String, path: String = "/") -> URL {
        URL(string: redirectURI + path + "?" + query)!
    }
}

private let idTokenWithEmail = "eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJodHRwczovL2FjY291bnRzLmdvb2dsZS5jb20iLCJlbWFpbCI6Ik93bmVyQEV4YW1wbGUuY29tIiwiZW1haWxfdmVyaWZpZWQiOnRydWUsInN1YiI6IjEifQ.sig"

@Suite struct ConnectorTests {
    @Test func fullSignInThroughLoopback() async throws {
        let opened = Mutex<AuthorizeRequest?>(nil)
        let browser = Recorder<(Int, String)>()
        let transport = StubTransport { request in
            if request.url?.absoluteString == tokenURL {
                return .json(#"{"access_token":"ya29.fresh","expires_in":3599,"refresh_token":"1//new-refresh","scope":"openid email https://www.googleapis.com/auth/gmail.modify","token_type":"Bearer","id_token":"\#(idTokenWithEmail)"}"#)
            }
            return .json(#"{"labels":[]}"#)
        }
        let store = InMemoryTokenStore()
        let connector = GoogleConnector(config: testConfig, openURL: { url in
            let authorize = AuthorizeRequest(url)
            opened.withLock { $0 = authorize }
            _ = Task {
                // A foreign state and an unrelated path don't complete the sign-in
                browser.append(try await get(authorize.callback("code=evil&state=wrong")))
                browser.append(try await get(authorize.callback("code=x&state=\(authorize.state)", path: "/favicon.ico")))
                browser.append(try await get(authorize.callback("code=4%2F0AY-code&scope=email&state=\(authorize.state)")))
            }
        }, store: store, transport: transport)

        let account = try await connector.signIn()
        #expect(account.email == "owner@example.com")

        let authorize = try #require(opened.withLock { $0 })
        #expect(authorize.redirectURI.hasPrefix("http://127.0.0.1:"))
        #expect(Int(authorize.redirectURI.split(separator: ":").last!)! > 0)

        let exchange = try #require(transport.requests(to: tokenURL).first)
        let form = exchange.formFields
        #expect(form["code"] == "4/0AY-code")
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["redirect_uri"] == authorize.redirectURI)
        #expect(form["client_secret"] == "GOCSPX-test")
        #expect(PKCE.challenge(for: form["code_verifier"] ?? "") == authorize.challenge)

        // The response reaches the browser before signIn returns
        try await waitUntil { browser.count == 3 }
        let pages = browser.all
        #expect(pages[0].0 == 400)
        #expect(pages[1].0 == 404)
        #expect(pages[2].0 == 200)
        #expect(pages[2].1.contains("return to ZestMail"))

        let saved = try #require(try store.load())
        #expect(saved == StoredTokens(email: "owner@example.com", refreshToken: "1//new-refresh",
                                      accessToken: "ya29.fresh", expiresAt: saved.expiresAt))

        // The listener is closed
        await #expect(throws: (any Error).self) { _ = try await get(authorize.callback("state=\(authorize.state)&code=again")) }

        // The backend works with the issued token
        _ = try await account.backend.listMailboxes()
        #expect(transport.requests.last?.bearer == "Bearer ya29.fresh")
    }

    @Test func emailFallsBackToGmailProfile() async throws {
        let transport = StubTransport { request in
            if request.url?.absoluteString == tokenURL {
                return .json(#"{"access_token":"ya29.a","expires_in":3599,"refresh_token":"1//r","token_type":"Bearer"}"#)
            }
            #expect(request.path == "/gmail/v1/users/me/profile")
            #expect(request.bearer == "Bearer ya29.a")
            return .json(#"{"emailAddress":"Owner@Example.com","messagesTotal":10,"threadsTotal":5,"historyId":"1"}"#)
        }
        let connector = GoogleConnector(config: testConfig, openURL: { url in
            let authorize = AuthorizeRequest(url)
            _ = Task { _ = try await get(authorize.callback("code=c&state=\(authorize.state)")) }
        }, store: InMemoryTokenStore(), transport: transport)
        #expect(try await connector.signIn().email == "owner@example.com")
    }

    @Test func missingRefreshTokenFails() async throws {
        let transport = StubTransport { _ in
            .json(#"{"access_token":"ya29.a","expires_in":3599,"token_type":"Bearer","id_token":"\#(idTokenWithEmail)"}"#)
        }
        let store = InMemoryTokenStore()
        let connector = GoogleConnector(config: testConfig, openURL: { url in
            let authorize = AuthorizeRequest(url)
            _ = Task { _ = try await get(authorize.callback("code=c&state=\(authorize.state)")) }
        }, store: store, transport: transport)
        await #expect(throws: GoogleSignInError.missingRefreshToken) { _ = try await connector.signIn() }
        #expect(try store.load() == nil)
    }

    @Test func signInWithoutMailScopeFails() async throws {
        let transport = StubTransport { _ in
            .json(#"{"access_token":"ya29.a","expires_in":3599,"refresh_token":"1//r","scope":"openid email","token_type":"Bearer","id_token":"\#(idTokenWithEmail)"}"#)
        }
        let store = InMemoryTokenStore()
        let connector = GoogleConnector(config: testConfig, openURL: { url in
            let authorize = AuthorizeRequest(url)
            _ = Task { _ = try await get(authorize.callback("code=c&state=\(authorize.state)")) }
        }, store: store, transport: transport)
        await #expect(throws: GoogleSignInError.mailAccessDenied) { _ = try await connector.signIn() }
        #expect(try store.load() == nil)
    }

    @Test func userDenialIsCancellation() async throws {
        let transport = StubTransport { _ in Issue.record("no token request expected"); return .init() }
        let connector = GoogleConnector(config: testConfig, openURL: { url in
            let authorize = AuthorizeRequest(url)
            _ = Task { _ = try await get(authorize.callback("error=access_denied&state=\(authorize.state)")) }
        }, store: InMemoryTokenStore(), transport: transport)
        await #expect(throws: CancellationError.self) { _ = try await connector.signIn() }
    }

    @Test func taskCancellationClosesListener() async throws {
        let opened = Mutex<AuthorizeRequest?>(nil)
        let connector = GoogleConnector(config: testConfig, openURL: { url in
            opened.withLock { $0 = AuthorizeRequest(url) }
        }, store: InMemoryTokenStore(), transport: StubTransport { _ in .init() })

        let task = Task { try await connector.signIn() }
        try await waitUntil { opened.withLock { $0 != nil } }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }

        let authorize = try #require(opened.withLock { $0 })
        await #expect(throws: (any Error).self) { _ = try await get(authorize.callback("code=c&state=\(authorize.state)")) }
    }

    @Test func signInTimesOut() async throws {
        let connector = GoogleConnector(config: testConfig, openURL: { _ in },
                                        store: InMemoryTokenStore(), transport: StubTransport { _ in .init() },
                                        signInTimeout: .milliseconds(200))
        await #expect(throws: GoogleSignInError.timedOut) { _ = try await connector.signIn() }
    }

    /// A Web application client answers to a fixed port, and another program can hold it.
    @Test func takenRedirectPortIsNamed() async throws {
        let pages = LoopbackPages(success: "", cancelled: "")
        let holder = try await LoopbackReceiver.start(expectedState: "a", pages: pages)
        defer { holder.stop() }
        await #expect(throws: LoopbackError.portInUse(holder.port)) {
            _ = try await LoopbackReceiver.start(
                expectedState: "b", fixed: LoopbackRedirect(port: holder.port, path: "/"), pages: pages)
        }
        #expect(GoogleSignInError.portInUse(3000).errorDescription
            == "Couldn’t wait for Google to answer: another app is using port 3000. Quit it and try again.")
    }

    @Test func restoreAndSignOut() async throws {
        let transport = StubTransport { _ in .init() }
        let store = InMemoryTokenStore()
        let connector = GoogleConnector(config: testConfig, openURL: { _ in Issue.record("no browser") },
                                        store: store, transport: transport)
        #expect(await connector.restore().isEmpty)

        try store.save(validTokens())
        let restored = try #require(await connector.restore().first)
        #expect(connector.kind == "gmail")
        #expect(restored.kind == "gmail")
        #expect(restored.email == "owner@example.com")
        #expect(transport.requests.isEmpty) // without a network

        await connector.signOut(email: "owner@example.com")
        #expect(try store.load() == nil)
        let revoke = try #require(transport.requests(to: revokeURL).first)
        #expect(revoke.formFields == ["token": "1//refresh"])
        #expect(await connector.restore().isEmpty)
    }
}

/// Fails the chosen operations, like Keychain when the user declines the request.
private final class FlakyTokenStore: TokenStore {
    let base: InMemoryTokenStore
    let unreadable: Set<String>
    private let refusesSaving: Mutex<Bool>

    init(_ base: InMemoryTokenStore, unreadable: Set<String> = [], refusesSaving: Bool = false) {
        self.base = base; self.unreadable = unreadable; self.refusesSaving = Mutex(refusesSaving)
    }

    func allowSaving() { refusesSaving.withLock { $0 = false } }
    func emails() throws -> [String] { try base.emails() }
    func load(email: String) throws -> StoredTokens? {
        if unreadable.contains(email) { throw KeychainError(status: -128) }
        return try base.load(email: email)
    }
    func save(_ tokens: StoredTokens) throws {
        if refusesSaving.withLock({ $0 }) { throw KeychainError(status: -128) }
        try base.save(tokens)
    }
    func delete(email: String) throws { try base.delete(email: email) }
    func loadLegacy() throws -> StoredTokens? { try base.loadLegacy() }
    func deleteLegacy() throws { try base.deleteLegacy() }
}

/// Cancels the sign-in in the middle of saving, like a user who gives up at the Keychain request.
private final class CancellingTokenStore: TokenStore {
    private let base: InMemoryTokenStore
    private let isArmed: Bool
    init(_ base: InMemoryTokenStore, isArmed: Bool) { self.base = base; self.isArmed = isArmed }
    func emails() throws -> [String] { try base.emails() }
    func load(email: String) throws -> StoredTokens? { try base.load(email: email) }
    func save(_ tokens: StoredTokens) throws {
        if isArmed { withUnsafeCurrentTask { $0?.cancel() } }
        try base.save(tokens)
    }
    func delete(email: String) throws { try base.delete(email: email) }
    func loadLegacy() throws -> StoredTokens? { try base.loadLegacy() }
    func deleteLegacy() throws { try base.deleteLegacy() }
}

@Suite struct SeveralMailboxesTests {
    private let work = validTokens(access: "work-access", email: "work@example.com", refresh: "1//work")
    private let home = validTokens(access: "home-access", email: "home@example.com", refresh: "1//home")

    private func connector(_ store: any TokenStore, _ transport: StubTransport = StubTransport { _ in .json(#"{"labels":[]}"#) },
                           openURL: @escaping @Sendable (URL) -> Void = { _ in Issue.record("no browser") }) -> GoogleConnector {
        GoogleConnector(config: testConfig, openURL: openURL, store: store, transport: transport)
    }

    @Test func restoresEachMailboxWithItsOwnTokens() async throws {
        let transport = StubTransport { _ in .json(#"{"labels":[]}"#) }
        let restored = await connector(InMemoryTokenStore(work, home), transport).restore()
        #expect(restored.map(\.email) == ["home@example.com", "work@example.com"])
        #expect(transport.requests.isEmpty)
        for account in restored { _ = try await account.backend.listMailboxes() }
        #expect(transport.requests.map(\.bearer) == ["Bearer home-access", "Bearer work-access"])
    }

    @Test func unreadableEntryDoesNotHideTheOther() async {
        let store = FlakyTokenStore(InMemoryTokenStore(work, home), unreadable: ["home@example.com"])
        #expect(await connector(store).restore().map(\.email) == ["work@example.com"])
    }

    @Test func signOutKeepsTheOtherMailbox() async throws {
        let store = InMemoryTokenStore(work, home)
        let transport = StubTransport { _ in .init() }
        let connector = connector(store, transport)
        await connector.signOut(email: "Work@Example.com")
        #expect(try store.load(email: work.email) == nil)
        #expect(try store.load(email: home.email) == home)
        #expect(transport.requests(to: revokeURL).map(\.formFields) == [["token": "1//work"]])
        #expect(await connector.restore().map(\.email) == ["home@example.com"])
    }

    /// Signs in as owner@example.com.
    private func signIn(_ store: InMemoryTokenStore) async throws -> (ConnectedAccount, GoogleConnector) {
        let transport = StubTransport { request in
            if request.url?.absoluteString == tokenURL {
                return .json(#"{"access_token":"ya29.fresh","expires_in":3599,"refresh_token":"1//fresh","token_type":"Bearer","id_token":"\#(idTokenWithEmail)"}"#)
            }
            return .json("{}")
        }
        let connector = connector(store, transport) { url in
            let authorize = AuthorizeRequest(url)
            _ = Task { _ = try await get(authorize.callback("code=c&state=\(authorize.state)")) }
        }
        return (try await connector.signIn(), connector)
    }

    @Test func signInAddsAMailbox() async throws {
        let store = InMemoryTokenStore(home)
        let (account, connector) = try await signIn(store)
        #expect(account.email == ownerEmail)
        #expect(try store.load(email: home.email) == home)
        #expect(await connector.restore().map(\.email) == ["home@example.com", ownerEmail])
    }

    @Test func signInAgainReplacesTheTokens() async throws {
        let store = InMemoryTokenStore(validTokens(), home)
        let (_, connector) = try await signIn(store)
        #expect(try store.load()?.refreshToken == "1//fresh")
        #expect(try store.load()?.accessToken == "ya29.fresh")
        #expect(try store.load(email: home.email) == home)
        #expect(await connector.restore().map(\.email) == ["home@example.com", ownerEmail])
    }

    @Test(arguments: [("owner@example.com", "owner@example.com", "consent"), (" ", nil, "consent select_account"),
                      (nil, nil, "consent select_account")] as [(String?, String?, String)])
    func expectedAddressGoesToGoogle(_ email: String?, _ hint: String?, _ prompt: String) async throws {
        let opened = Recorder<URL>()
        let connector: any BrowserSignInConnector = connector(InMemoryTokenStore(), tokenTransport()) { url in
            opened.append(url)
            Self.answer(url)
        }
        _ = try await connector.signIn(expecting: email)
        let items = URLComponents(url: try #require(opened.all.first), resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "login_hint" }?.value == hint)
        #expect(items.first { $0.name == "prompt" }?.value == prompt)
    }

    // MARK: Abandoned sign-ins

    private func tokenTransport(_ profile: @escaping @Sendable () async throws -> Void = {}) -> StubTransport {
        StubTransport { request in
            if request.url?.absoluteString == tokenURL {
                return .json(#"{"access_token":"ya29.fresh","expires_in":3599,"refresh_token":"1//fresh","token_type":"Bearer","id_token":"\#(idTokenWithEmail)"}"#)
            }
            try await profile()
            return .json("{}")
        }
    }

    /// The browser comes back with a code at once.
    private static func answer(_ url: URL) {
        let authorize = AuthorizeRequest(url)
        _ = Task { _ = try await get(authorize.callback("code=c&state=\(authorize.state)")) }
    }

    /// Cancelled when Google has already issued the tokens, or even while Keychain is saving them.
    @Test(arguments: [true, false], [true, false])
    func cancelledSignInLeavesNoTokens(_ duringSave: Bool, _ wasConnected: Bool) async throws {
        let base = wasConnected ? InMemoryTokenStore(validTokens(), home) : InMemoryTokenStore(home)
        let before = try base.load()
        let store = CancellingTokenStore(base, isArmed: duringSave)
        let transport = tokenTransport { if !duringSave { withUnsafeCurrentTask { $0?.cancel() } } }
        let connector = connector(store, transport, openURL: Self.answer)
        let task = Task { try await connector.signIn() }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try base.load() == before)
        #expect(try base.load(email: home.email) == home)
        // Revoking would end the session that is in use too
        #expect(transport.requests(to: tokenURL).count == 1 && transport.requests(to: revokeURL).isEmpty)
    }

    @Test func supersededSignInDoesNotReplaceTheNewerTokens() async throws {
        let store = InMemoryTokenStore(), exchanges = Recorder<Int>()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let transport = StubTransport { request in
            guard request.url?.absoluteString == tokenURL else { return .json("{}") }
            exchanges.append(1)
            let number = exchanges.count
            if number == 1 { for await _ in gate { break } }
            return .json(#"{"access_token":"a\#(number)","expires_in":3599,"refresh_token":"1//\#(number)","token_type":"Bearer","id_token":"\#(idTokenWithEmail)"}"#)
        }
        let connector = connector(store, transport, openURL: Self.answer)
        // Abandoned without being cancelled
        let first = Task { try await connector.signIn() }
        try await waitUntil { exchanges.count == 1 }
        _ = try await connector.signIn()
        open.yield()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        #expect(try store.load()?.refreshToken == "1//2")
    }

    // MARK: The single entry of earlier versions

    @Test func legacyEntryMovesUnderItsAddress() async throws {
        let store = InMemoryTokenStore(home, legacy: validTokens())
        let transport = StubTransport { _ in .json(#"{"labels":[]}"#) }
        let connector = connector(store, transport)
        let restored = await connector.restore()
        #expect(restored.map(\.email) == ["home@example.com", ownerEmail])
        #expect(try store.load() == (try store.load(email: "OWNER@example.com")))
        #expect(try store.load()?.refreshToken == "1//refresh")
        #expect(try store.loadLegacy() == nil)
        #expect(transport.requests.isEmpty)
        // The session works, and the next launch finds the same mailboxes
        _ = try await #require(restored.last).backend.listMailboxes()
        #expect(transport.requests.last?.bearer == "Bearer old-access")
        #expect(await connector.restore().map(\.email) == ["home@example.com", ownerEmail])
    }

    @Test func legacyEntryDoesNotReplaceANewerSession() async throws {
        let newer = validTokens(access: "newer", refresh: "1//newer")
        let store = InMemoryTokenStore(newer, legacy: validTokens())
        #expect(await connector(store).restore().count == 1)
        #expect(try store.load() == newer)
        #expect(try store.loadLegacy() == nil)
    }

    @Test func legacySessionSurvivesAFailedMove() async throws {
        let base = InMemoryTokenStore(legacy: validTokens())
        let store = FlakyTokenStore(base, refusesSaving: true)
        let connector = connector(store)
        #expect(await connector.restore().map(\.email) == [ownerEmail])
        #expect(try base.loadLegacy() != nil)
        store.allowSaving()
        #expect(await connector.restore().map(\.email) == [ownerEmail])
        #expect(try base.loadLegacy() == nil)
        #expect(try base.load() != nil)
    }

    @Test func signOutDeletesAnUnmovedLegacyEntry() async throws {
        let store = InMemoryTokenStore(home, legacy: validTokens())
        let transport = StubTransport { _ in .init() }
        let connector = connector(store, transport)
        await connector.signOut(email: ownerEmail)
        #expect(try store.loadLegacy() == nil)
        #expect(transport.requests(to: revokeURL).map(\.formFields) == [["token": "1//refresh"]])
        #expect(await connector.restore().map(\.email) == ["home@example.com"])
    }
}

private func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { Issue.record("condition not met in time"); return }
        try await Task.sleep(for: .milliseconds(10))
    }
}
