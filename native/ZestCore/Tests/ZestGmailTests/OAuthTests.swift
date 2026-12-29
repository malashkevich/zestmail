import ZestAuth
import ZestCore
import Foundation
import Testing
@testable import ZestGmail

@Suite struct PKCETests {
    @Test func rfc7636AppendixBVector() {
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(pkce.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func randomVerifierIsValid() {
        let a = PKCE.random(), b = PKCE.random()
        #expect(a.verifier != b.verifier)
        #expect((43...128).contains(a.verifier.count))
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        #expect(a.verifier.allSatisfy(allowed.contains))
        #expect(a.challenge == PKCE.challenge(for: a.verifier))
        #expect(!a.challenge.contains("="))
    }
}

@Suite struct OAuthRequestTests {
    @Test func authorizeURLContents() throws {
        let client = OAuthClient(config: testConfig, transport: StubTransport { _ in .init() })
        let url = client.authorizeURL(redirectURI: "http://127.0.0.1:53111", state: "st-1", challenge: "ch+/=")
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "accounts.google.com")
        #expect(components.path == "/o/oauth2/v2/auth")
        let items = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        #expect(items == [
            "client_id": "123-abc.apps.googleusercontent.com",
            "redirect_uri": "http://127.0.0.1:53111",
            "response_type": "code",
            "scope": "openid email profile https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/calendar.events "
                + "https://www.googleapis.com/auth/calendar.calendarlist.readonly https://www.googleapis.com/auth/calendar.freebusy "
                + "https://www.googleapis.com/auth/contacts.readonly https://www.googleapis.com/auth/contacts.other.readonly "
                + "https://www.googleapis.com/auth/gmail.settings.basic",
            "state": "st-1",
            "code_challenge": "ch+/=",
            "code_challenge_method": "S256",
            "access_type": "offline",
            "prompt": "consent select_account",
        ])
        // The secret never gets into the browser address; "+" is encoded rather than left as a space
        #expect(!url.absoluteString.contains("GOCSPX"))
        #expect(url.absoluteString.contains("code_challenge=ch%2B%2F%3D"))
        #expect(url.absoluteString.contains("scope=openid%20email%20profile%20https%3A%2F%2F"))
    }

    /// The hint is there to skip the account chooser, so the chooser is not asked for.
    @Test func authorizeURLWithAnExpectedAddress() throws {
        let client = OAuthClient(config: testConfig, transport: StubTransport { _ in .init() })
        let url = client.authorizeURL(redirectURI: "http://127.0.0.1:1", state: "s", challenge: "c", loginHint: "me+mail@example.com")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.filter { $0.name == "login_hint" }.map(\.value) == ["me+mail@example.com"])
        #expect(items.filter { $0.name == "prompt" }.map(\.value) == ["consent"])
        #expect(url.absoluteString.contains("login_hint=me%2Bmail%40example.com"))
    }

    @Test func codeExchangeFormBody() async throws {
        let transport = StubTransport { _ in
            .json(#"{"access_token":"ya29.a","expires_in":3599,"refresh_token":"1//r","scope":"openid","token_type":"Bearer","id_token":"x.y.z"}"#)
        }
        let client = OAuthClient(config: testConfig, transport: transport)
        let response = try await client.exchange(code: "4/0AY code+", verifier: "verif", redirectURI: "http://127.0.0.1:5000")
        #expect(response.access_token == "ya29.a")
        #expect(response.refresh_token == "1//r")

        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == tokenURL)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(request.formFields == [
            "client_id": "123-abc.apps.googleusercontent.com",
            "client_secret": "GOCSPX-test",
            "code": "4/0AY code+",
            "code_verifier": "verif",
            "grant_type": "authorization_code",
            "redirect_uri": "http://127.0.0.1:5000",
        ])
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(body.contains("code=4%2F0AY%20code%2B"))
    }

    @Test func refreshFormBodyWithoutSecret() async throws {
        let transport = StubTransport { _ in refreshReply() }
        let client = OAuthClient(config: GoogleOAuthConfig(clientID: "cid"), transport: transport)
        _ = try await client.refresh(refreshToken: "1//refresh")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == tokenURL)
        #expect(request.formFields == ["client_id": "cid", "grant_type": "refresh_token", "refresh_token": "1//refresh"])
    }

    @Test func tokenEndpointErrorCarriesCode() async throws {
        let transport = StubTransport { _ in
            .json(#"{"error":"invalid_grant","error_description":"Bad Request"}"#, status: 400)
        }
        let client = OAuthClient(config: testConfig, transport: transport)
        await #expect(throws: TokenEndpointError(status: 400, code: "invalid_grant", description: "Bad Request")) {
            _ = try await client.exchange(code: "c", verifier: "v", redirectURI: "r")
        }
    }

    @Test func revokeFormBody() async throws {
        let transport = StubTransport { _ in .init() }
        let client = OAuthClient(config: testConfig, transport: transport)
        await client.revoke(token: "1//refresh")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == revokeURL)
        #expect(request.httpMethod == "POST")
        #expect(request.formFields == ["token": "1//refresh"])
    }

    @Test func idTokenEmail() {
        let payload = "eyJpc3MiOiJodHRwczovL2FjY291bnRzLmdvb2dsZS5jb20iLCJlbWFpbCI6Ik93bmVyQEV4YW1wbGUuY29tIiwiZW1haWxfdmVyaWZpZWQiOnRydWUsInN1YiI6IjEifQ"
        #expect(IDToken.email(from: "eyJhbGciOiJSUzI1NiJ9.\(payload).sig") == "owner@example.com")
        let unverified = Base64URL.encode(Data(#"{"email":"a@b.c","email_verified":false}"#.utf8))
        #expect(IDToken.email(from: "h.\(unverified).s") == nil)
        // In Google's documentation email_verified is a string
        func token(_ verified: String) -> String {
            "h.\(Base64URL.encode(Data(#"{"email":"a@b.c","email_verified":"\#(verified)"}"#.utf8))).s"
        }
        #expect(IDToken.email(from: token("true")) == "a@b.c")
        #expect(IDToken.email(from: token("false")) == nil)
        #expect(IDToken.email(from: "garbage") == nil)
        #expect(IDToken.email(from: nil) == nil)
    }
}
