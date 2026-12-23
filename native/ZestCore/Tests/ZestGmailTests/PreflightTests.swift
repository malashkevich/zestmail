import ZestAuth
import ZestCore
import Foundation
import Testing
@testable import ZestGmail

// Defects found while checking against the documentation before the first sign-in to the real Gmail.

private func error(_ status: Int, _ message: String, reason: String, info: String? = nil, name: String = "PERMISSION_DENIED")
    -> StubTransport.Reply {
    let details = info.map { #","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"\#($0)","domain":"googleapis.com"},{"@type":"type.googleapis.com/google.rpc.Help","links":[]}]"# } ?? ""
    return .json(#"{"error":{"code":\#(status),"message":"\#(message)","errors":[{"message":"\#(message)","domain":"global","reason":"\#(reason)"}],"status":"\#(name)"\#(details)}}"#, status: status)
}

@Suite struct PreflightBackendTests {
    @Test func oddHeadersDoNotBreakTheMessage() throws {
        let json = #"{"id":"x","payload":{"headers":[{"name":"Subject"},{"value":"lost"},{"name":"From","value":"a@b.c"}]}}"#
        let header = GmailHeaderMapper.header(from: try JSONDecoder().decode(GmailMessage.self, from: Data(json.utf8)))
        #expect(header.subject == "")
        #expect(header.from == [EmailAddress(email: "a@b.c")])
        #expect(!header.hasAttachments)
    }

    /// The documentation does not promise payload.mimeType with format=metadata; it does promise headers.
    @Test(arguments: [
        (#"{"headers":[{"name":"Content-Type","value":"Multipart/Mixed; boundary=\"b\""}]}"#, true),
        (#"{"headers":[{"name":"Content-Type","value":"multipart/alternative; boundary=b"}]}"#, false),
        (#"{"mimeType":"text/html","headers":[{"name":"Content-Type","value":"multipart/mixed"}]}"#, false),
        (#"{"mimeType":"application/pdf","filename":"scan.pdf"}"#, true),
        (#"{"mimeType":"application/pdf"}"#, true),
        (#"{"mimeType":"text/plain","filename":""}"#, false),
    ])
    func attachmentsFromHeadersOnly(payload: String, expected: Bool) throws {
        let message = try JSONDecoder().decode(GmailMessage.self, from: Data(#"{"id":"x","payload":\#(payload)}"#.utf8))
        #expect(GmailHeaderMapper.header(from: message).hasAttachments == expected)
    }

    @Test func base64URLRoundTrip() {
        for count in 0..<200 {
            let original = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 251 &+ count) })
            let encoded = Base64URL.encode(original)
            #expect(!encoded.contains { "+/=".contains($0) })
            #expect(Base64URL.decode(encoded) == original)
            #expect(Base64URL.decode(original.base64EncodedString()) == original)
        }
        #expect(Base64URL.decode("-_\r\n -_") == Data([0xFB, 0xFF, 0xBF]))
        #expect(Base64URL.decode("!") == nil)
    }

    /// A deadline over a minute: don't sleep inside the request but hand it to the engine whole.
    @Test func longRetryAfterIsReportedAtOnce() async throws {
        let sleeps = Recorder<TimeInterval>()
        let (backend, transport) = try makeBackend(sleeps: sleeps) { _ in .json("{}", status: 429, headers: ["Retry-After": "300"]) }
        await #expect(throws: BackendError.rateLimited(retryAfter: 300)) { _ = try await backend.fetchRaw(RemoteMessageID("x")) }
        #expect(sleeps.count == 0)
        #expect(transport.requests.count == 1)
    }

    @Test func retryTimeInMessageText() async throws {
        let until = Date().addingTimeInterval(600).ISO8601Format(.iso8601).replacingOccurrences(of: "Z", with: ".123Z")
        let (backend, transport) = try makeBackend { _ in
            error(429, "User-rate limit exceeded.  Retry after \(until)", reason: "rateLimitExceeded", name: "RESOURCE_EXHAUSTED")
        }
        await #expect { _ = try await backend.send(Data("x".utf8), replyingTo: nil) } throws: {
            if case BackendError.rateLimited(let wait?) = $0 { (590...600).contains(wait) } else { false }
        }
        #expect(transport.requests.count == 1)
    }

    @Test(arguments: [
        ("The domain administrators have disabled Gmail apps.", "domainPolicy", String?.none),
        ("Gmail API has not been used in project 1 before or it is disabled.", "accessNotConfigured", "SERVICE_DISABLED"),
    ])
    func policyRefusalIsReadableAndNotRetried(message: String, reason: String, info: String?) async throws {
        let (backend, transport) = try makeBackend { _ in error(403, message, reason: reason, info: info) }
        await #expect(throws: BackendError.server(status: 403, message: message)) { _ = try await backend.listMailboxes() }
        #expect(transport.requests.count == 1)
    }

    @Test func tooLargeForJSONIsReadable() async throws {
        let (backend, transport) = try makeBackend { _ in
            StubTransport.Reply(status: 413, body: Data("<html>413</html>".utf8), headers: ["Content-Type": "text/html"])
        }
        await #expect { _ = try await backend.send(Data("x".utf8), replyingTo: nil) } throws: {
            if case BackendError.server(413, let message) = $0 { message.contains("smaller attachments") } else { false }
        }
        #expect(transport.requests.count == 1)
    }
}

@Suite struct PreflightTokenTests {
    private func provider(_ store: InMemoryTokenStore, _ handler: @escaping StubTransport.Handler) throws -> TokenProvider {
        TokenProvider(client: OAuthClient(config: testConfig, transport: StubTransport(handler)), store: store, email: ownerEmail, initial: try store.load())
    }

    /// The engine would take server(400) from the token server for a rejected cursor and server(4xx) for a
    /// refused action.
    @Test(arguments: [(400, "admin_policy_enforced"), (401, "invalid_client"), (400, "invalid_request")])
    func refusedRefreshNeedsSignInButKeepsToken(status: Int, code: String) async throws {
        let store = InMemoryTokenStore(expiredTokens())
        let tokens = try provider(store) { _ in .json(#"{"error":"\#(code)"}"#, status: status) }
        await #expect(throws: BackendError.authenticationRequired) { _ = try await tokens.accessToken() }
        #expect(try store.load()?.refreshToken == "1//refresh")
    }

    @Test func throttledRefreshIsRateLimited() async throws {
        let tokens = try provider(InMemoryTokenStore(expiredTokens())) { _ in .json("{}", status: 429) }
        await #expect(throws: BackendError.rateLimited(retryAfter: nil)) { _ = try await tokens.accessToken() }
    }

    /// While the refresh was running, the user signed in to the mailbox again: neither success nor refusal
    /// touches the new entry.
    @Test(arguments: [true, false]) func lateRefreshLeavesNewSessionAlone(succeeds: Bool) async throws {
        let store = InMemoryTokenStore(expiredTokens())
        let renewed = StoredTokens(email: ownerEmail, refreshToken: "1//renewed")
        let tokens = try provider(store) { _ in
            try store.save(renewed)
            return succeeds ? refreshReply() : .json(#"{"error":"invalid_grant"}"#, status: 400)
        }
        _ = try? await tokens.accessToken()
        #expect(try store.load() == renewed)
    }

    /// The same after signing out: the entry must not come back to life.
    @Test func lateRefreshDoesNotUndoSignOut() async throws {
        let store = InMemoryTokenStore(expiredTokens())
        let tokens = try provider(store) { _ in try store.delete(); return refreshReply() }
        _ = try await tokens.accessToken()
        #expect(try store.load() == nil)
    }
}

@Suite struct PreflightSignInTests {
    /// A complete sign-in in which Gmail answers the `profile` check.
    private func signIn(store: InMemoryTokenStore, profile: @escaping @Sendable () throws -> StubTransport.Reply) async throws -> String {
        let payload = Base64URL.encode(Data(#"{"email":"owner@example.com","email_verified":true}"#.utf8))
        let transport = StubTransport { request in
            if request.url?.absoluteString == tokenURL {
                return .json(#"{"access_token":"a","expires_in":3599,"refresh_token":"1//r","scope":"openid https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/gmail.modify","token_type":"Bearer","id_token":"h.\#(payload).s"}"#)
            }
            #expect(request.path.hasSuffix("/profile"))
            return try profile()
        }
        let connector = GoogleConnector(config: testConfig, openURL: { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
            let callback = URL(string: value("redirect_uri") + "/?code=c&state=" + value("state"))!
            _ = Task { _ = try await URLSession(configuration: .ephemeral).data(from: callback) }
        }, store: store, transport: transport)
        return try await connector.signIn().email
    }

    @Test func disabledAPIFailsTheSignIn() async throws {
        let store = InMemoryTokenStore()
        await #expect(throws: GoogleSignInError.gmailUnavailable("Gmail API has not been used in project 1")) {
            _ = try await signIn(store: store) { error(403, "Gmail API has not been used in project 1", reason: "accessNotConfigured") }
        }
        #expect(try store.load() == nil)
    }

    @Test func passingFailureDoesNotBlockTheSignIn() async throws {
        let store = InMemoryTokenStore()
        #expect(try await signIn(store: store) { throw URLError(.timedOut) } == "owner@example.com")
        #expect(try await signIn(store: store) { error(403, "slow", reason: "rateLimitExceeded") } == "owner@example.com")
        #expect(try store.load()?.refreshToken == "1//r")
    }

    @Test func keychainErrorIsReadable() {
        #expect(KeychainError(status: -25293).localizedDescription.contains("(-25293)"))
        #expect(KeychainError(status: -25293).localizedDescription.contains("Keychain"))
    }
}

@Suite struct LoggingTests {
    private func logged(_ request: URLRequest, _ handler: @escaping StubTransport.Handler) async -> HTTPLogEntry? {
        let entries = Recorder<HTTPLogEntry>()
        _ = try? await LoggingTransport(base: StubTransport(handler), log: { entries.append($0) }).send(request)
        #expect(entries.count == 1)
        return entries.all.first
    }

    private func request(_ url: String, method: String = "GET", body: String? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        request.setValue("Bearer SECRET", forHTTPHeaderField: "Authorization")
        request.httpBody = body.map { Data($0.utf8) }
        return request
    }

    @Test func showsWhatIsNeededAndHidesTheRest() async throws {
        let list = request(gmailURL + "messages?maxResults=50&labelIds=INBOX&q=SECRET&pageToken=SECRET")
        let entry = try #require(await logged(list) { _ in .json(#"{"snippet":"SECRET"}"#) })
        #expect(entry.text.hasPrefix("GET messages?maxResults=50&labelIds=INBOX&q=…&pageToken=… → 200 "))
        #expect(!entry.isFailure && !entry.text.contains("SECRET"))

        let headers = try #require(await logged(request(gmailURL + "messages/abc?format=metadata&metadataHeaders=From")) { _ in notFoundReply })
        #expect(headers.text.hasPrefix("GET messages/abc?format=metadata → 404 "))
        #expect(headers.text.hasSuffix("NOT_FOUND/notFound"))
        #expect(!headers.isFailure)
    }

    @Test func failuresCarryReasonsButNotMessages() async throws {
        let refused = try #require(await logged(request(gmailURL + "profile")) { _ in
            error(403, "Delegation denied for SECRET@example.com", reason: "accessNotConfigured", info: "SERVICE_DISABLED")
        })
        #expect(refused.text.hasSuffix("PERMISSION_DENIED/accessNotConfigured/SERVICE_DISABLED"))
        #expect(refused.isFailure && !refused.text.contains("SECRET"))

        let token = try #require(await logged(request(tokenURL, method: "POST", body: "refresh_token=SECRET")) { _ in
            .json(#"{"error":"invalid_grant","error_subtype":"invalid_rapt","error_description":"x"}"#, status: 400)
        })
        #expect(token.text.hasPrefix("POST /token → 400 "))
        #expect(token.text.hasSuffix("invalid_grant/invalid_rapt"))

        let offline = try #require(await logged(request(gmailURL + "profile")) { _ in throw URLError(.notConnectedToInternet) })
        #expect(offline.text.hasPrefix("GET profile → URLError -1009 "))
        #expect(offline.isFailure)
        let cancelled = try #require(await logged(request(gmailURL + "profile")) { _ in throw URLError(.cancelled) })
        #expect(!cancelled.isFailure)
    }

    @Test func decodingErrorsHaveNoValues() {
        #expect(throws: DecodingError.self) {
            do { _ = try JSONDecoder().decode(GmailMessageList.self, from: Data(#"{"messages":[{"id":5,"threadId":"SECRET"}]}"#.utf8)) } catch let error as DecodingError {
                #expect(GmailLog.describe(error) == "type mismatch at messages.0.id")
                throw error
            }
        }
    }
}
