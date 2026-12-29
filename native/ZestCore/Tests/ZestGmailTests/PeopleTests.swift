import Foundation
import Testing
import ZestAuth
import ZestCore
@testable import ZestGmail

/// Recorded shapes: the fields and errors as Google's reference describes them. Never run against the real service.
struct PeopleTests {
    private func make(sleeps: Recorder<TimeInterval> = Recorder(), _ handler: @escaping StubTransport.Handler) -> (GooglePeopleBackend, StubTransport) {
        let transport = StubTransport(handler)
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport), store: InMemoryTokenStore(validTokens()),
                                     email: ownerEmail, initial: validTokens())
        return (GooglePeopleBackend(tokens: provider, transport: transport, sleep: { sleeps.append($0) }), transport)
    }
    private func cursor(_ text: String) -> SyncCursor { SyncCursor(rawValue: Data(text.utf8)) }

    @Test func contactsAreReadAcrossPages() async throws {
        let (backend, transport) = make { request in
            request.query("pageToken").isEmpty ? .json("""
                {"connections":[
                 {"resourceName":"people/c1","etag":"x","metadata":{"objectType":"PERSON"},
                  "names":[{"displayName":"A. Nickname"},{"metadata":{"primary":true},"displayName":"Ann Example","unstructuredName":"Ann Example"}],
                  "emailAddresses":[{"value":"ann@home.example"},{"metadata":{"primary":true},"value":"ann@example.com"}]},
                 {"resourceName":"people/c2","names":[{"displayName":"No Address"}]}],
                 "nextPageToken":"p2","totalPeople":3,"totalItems":3}
                """) : .json(#"{"connections":[{"resourceName":"people/c3","emailAddresses":[{"value":"desk@example.com"}]}],"nextSyncToken":"s1"}"#)
        }
        let changes = try await backend.changes(in: .saved, since: nil)
        #expect(changes.upserts == [RemoteContact(id: .init("people/c1"), name: "Ann Example", emails: ["ann@example.com", "ann@home.example"]),
                                    RemoteContact(id: .init("people/c3"), emails: ["desk@example.com"])])
        #expect(changes.nextCursor == cursor("s1") && !changes.resetRequired)
        let first = transport.requests[0], second = transport.requests[1]
        #expect(first.url?.absoluteString.hasPrefix("https://people.googleapis.com/v1/people/me/connections?") == true && first.bearer == "Bearer old-access")
        #expect(first.query("personFields") == ["names,emailAddresses,metadata"] && first.query("pageSize") == ["1000"])
        #expect(first.query("requestSyncToken") == ["true"] && first.query("syncToken").isEmpty)
        #expect(second.query("pageToken") == ["p2"] && second.query("personFields") == first.query("personFields") && second.query("requestSyncToken") == ["true"])
    }

    @Test func laterReadsBringChangesAndDeletions() async throws {
        let (backend, transport) = make { _ in .json("""
            {"otherContacts":[{"resourceName":"otherContacts/c1","metadata":{"deleted":true}},
             {"resourceName":"otherContacts/c3","metadata":{"previousResourceNames":["otherContacts/c2"]},"emailAddresses":[{"value":"new@example.com"}]}],
             "nextSyncToken":"s2"}
            """) }
        let changes = try await backend.changes(in: .other, since: cursor("s1"))
        #expect(changes.removals == [.init("otherContacts/c1"), .init("otherContacts/c2")] && changes.upserts.map(\.id.rawValue) == ["otherContacts/c3"])
        let request = transport.requests[0]
        #expect(request.path == "/v1/otherContacts" && request.query("readMask") == ["names,emailAddresses,metadata"] && request.query("syncToken") == ["s1"])
    }

    @Test(arguments: [
        (#"{"error":{"code":400,"message":"Sync token is expired. Clear local cache and retry call without the sync token.","status":"FAILED_PRECONDITION","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"EXPIRED_SYNC_TOKEN","domain":"people.googleapis.com"}]}}"#, 400),
        (#"{"error":{"code":410,"message":"Gone"}}"#, 410),
    ])
    func anExpiredTokenAsksForAReset(_ body: String, _ status: Int) async throws {
        let (backend, _) = make { _ in .json(body, status: status) }
        #expect(try await backend.changes(in: .saved, since: cursor("old")).resetRequired)
    }

    @Test func refusals() async throws {
        let (denied, _) = make { _ in .json(#"{"error":{"code":403,"message":"Request had insufficient authentication scopes.","status":"PERMISSION_DENIED","details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}"#, status: 403) }
        await #expect(throws: PeopleError.accessNotGranted) { _ = try await denied.changes(in: .saved, since: nil) }
        let (disabled, _) = make { _ in .json(#"{"error":{"code":403,"message":"People API is disabled.","status":"PERMISSION_DENIED","details":[{"reason":"SERVICE_DISABLED"}]}}"#, status: 403) }
        await #expect(throws: PeopleError.serviceUnavailable("People API is disabled.")) { _ = try await disabled.changes(in: .saved, since: nil) }
        let sleeps = Recorder<TimeInterval>()
        let (limited, _) = make(sleeps: sleeps) { _ in .json(#"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED"}}"#, status: 429) }
        await #expect(throws: BackendError.rateLimited(retryAfter: nil)) { _ = try await limited.changes(in: .saved, since: nil) }
        #expect(sleeps.count == GooglePeopleBackend.maxRetries)
    }

    @Test func ownerProfile() async throws {
        let (backend, transport) = make { _ in .json("""
            {"resourceName":"people/1","etag":"x",
             "names":[{"displayName":"Nick"},{"metadata":{"primary":true},"displayName":"Owner Example"}],
             "photos":[{"metadata":{"primary":true},"url":"https://lh3.example/a/generated=s100","default":true},{"url":"https://lh3.example/a/own=s100"}]}
            """) }
        #expect(try await backend.profile() == RemoteProfile(name: "Owner Example", photoURL: URL(string: "https://lh3.example/a/own=s100")))
        let request = transport.requests[0]
        #expect(request.path == "/v1/people/me" && request.query("personFields") == ["names,photos"])

        let (generated, _) = make { _ in .json(#"{"names":[{"displayName":"Owner"}],"photos":[{"url":"https://lh3.example/a/x","default":true}]}"#) }
        #expect(try await generated.profile() == RemoteProfile(name: "Owner"))
    }

    /// A session from before the app asked for the profile: no profile, and no error either.
    @Test func ownerProfileWithoutAccess() async throws {
        for body in [#"{"resourceName":"people/1","etag":"x"}"#, #"{"names":[],"photos":[]}"#] {
            let (empty, _) = make { _ in .json(body) }
            #expect(try await empty.profile() == nil)
        }
        for reason in ["ACCESS_TOKEN_SCOPE_INSUFFICIENT", "SERVICE_DISABLED", "SOMETHING_ELSE"] {
            let (refused, _) = make { _ in .json(#"{"error":{"code":403,"message":"No.","status":"PERMISSION_DENIED","details":[{"reason":"\#(reason)"}]}}"#, status: 403) }
            #expect(try await refused.profile() == nil, "\(reason)")
        }
        let (unauthorized, _) = make { request in
            request.url?.host() == "oauth2.googleapis.com" ? refreshReply() : .json(#"{"error":{"code":401,"status":"UNAUTHENTICATED"}}"#, status: 401)
        }
        #expect(try await unauthorized.profile() == nil)
        let (broken, _) = make { _ in .json(#"{"error":{"code":500}}"#, status: 500) }
        await #expect(throws: BackendError.self) { _ = try await broken.profile() }
    }

    @Test func sendAsAddresses() async throws {
        let (backend, transport) = try makeBackend { _ in .json("""
            {"sendAs":[
             {"sendAsEmail":"owner@example.com","displayName":"","replyToAddress":"","signature":"","isPrimary":true},
             {"sendAsEmail":"sales@example.com","displayName":"Sales","replyToAddress":"desk@example.com","signature":"<div>Sales</div>","isDefault":true,"treatAsAlias":true,"verificationStatus":"accepted"},
             {"sendAsEmail":"new@example.com","displayName":"New","verificationStatus":"pending"}]}
            """) }
        #expect(try await backend.listIdentities() == [
            RemoteIdentity(email: "owner@example.com", isPrimary: true),
            RemoteIdentity(email: "sales@example.com", name: "Sales", replyTo: "desk@example.com", isDefault: true, signatureHTML: "<div>Sales</div>"),
        ])
        #expect(transport.requests.map(\.call) == ["GET settings/sendAs"])
    }
}
