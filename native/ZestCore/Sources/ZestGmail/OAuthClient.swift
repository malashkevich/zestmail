import ZestAuth
import ZestCore
import CryptoKit
import Foundation

/// Sign-in errors that don't reduce to `BackendError`. Cancellation by the user is `CancellationError`.
public enum GoogleSignInError: Error, Sendable, Equatable, LocalizedError {
    /// The user did not finish signing in in the browser in the time given.
    case timedOut
    /// Google returned an error to the redirect address (other than the user's refusal).
    case authorizationFailed(String)
    /// Google did not accept the code (expired, wrong client, wrong verifier).
    case tokenExchangeFailed(String)
    /// The user signed in but did not allow access to mail.
    case mailAccessDenied
    /// Google did not issue a refresh token, so staying signed in is impossible.
    case missingRefreshToken
    /// Could not find out the mailbox address.
    case missingEmail
    /// Could not start the local listener for the redirect address.
    case listenerFailed(String)
    /// Another program on this Mac listens on the port Google answers to.
    case portInUse(UInt16)
    /// Sign-in succeeded but Gmail itself refuses: the API is not enabled in the project, a domain ban, no
    /// Gmail.
    case gmailUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .timedOut: "Signing in with Google took too long. Try again."
        case .authorizationFailed(let reason): "Google refused the sign-in (\(reason))."
        case .tokenExchangeFailed(let reason): "Google didn’t accept the sign-in: \(reason)"
        case .mailAccessDenied: "ZestMail needs permission to read and send mail. Sign in again and allow access to Gmail."
        case .missingRefreshToken: "Google let you in only for an hour. Sign in again to stay connected."
        case .missingEmail: "Google didn’t say which mailbox was signed in."
        case .listenerFailed(let reason): "Couldn’t wait for Google to answer: \(reason)"
        case .portInUse(let port): "Couldn’t wait for Google to answer: another app is using port \(port). Quit it and try again."
        case .gmailUnavailable(let reason): "You’re signed in, but Gmail refused access: \(reason)"
        }
    }
}

/// PKCE (RFC 7636), the S256 method.
struct PKCE: Sendable, Equatable {
    let verifier: String
    let challenge: String

    init(verifier: String) {
        self.verifier = verifier
        self.challenge = Self.challenge(for: verifier)
    }

    /// 32 random bytes → 43 base64url characters, within the 43…128 of RFC 7636.
    static func random() -> PKCE { PKCE(verifier: randomURLSafeString(bytes: 32)) }

    static func challenge(for verifier: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
}

enum GoogleEndpoints {
    static let authorize = "https://accounts.google.com/o/oauth2/v2/auth"
    static let token = "https://oauth2.googleapis.com/token"
    static let revoke = "https://oauth2.googleapis.com/revoke"
    static let gmail = "https://gmail.googleapis.com/gmail/v1/users/me/"
    static let gmailUpload = "https://gmail.googleapis.com/upload/gmail/v1/users/me/"
    /// gmail.modify: reading, labels, sending, Trash (without permanent deletion). openid email: so that the
    /// mailbox address comes in id_token together with the tokens.
    static let mailScope = "https://www.googleapis.com/auth/gmail.modify"
    static let calendar = "https://www.googleapis.com/calendar/v3/"
    /// The narrowest set for the calendar: reading and changing events, the list of calendars, who is busy when.
    /// The user can untick them: mail works without the calendar.
    static let calendarScopes = [
        "https://www.googleapis.com/auth/calendar.events",
        "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
        "https://www.googleapis.com/auth/calendar.freebusy",
    ]
    static let people = "https://people.googleapis.com/v1/"
    /// Reading the address book: the user's contacts, and those Google collects from the correspondence. Optional like the
    /// calendar. The addresses the user can send from need nothing more than `mailScope`.
    static let contactScopes = [
        "https://www.googleapis.com/auth/contacts.readonly",
        "https://www.googleapis.com/auth/contacts.other.readonly",
    ]
    /// Creating and deleting filters, to block senders also when this Mac is off. Optional like the calendar.
    static let filterScope = "https://www.googleapis.com/auth/gmail.settings.basic"
    /// The owner's name and photo.
    static let profileScope = "profile"
    static let scopes = ["openid", "email", profileScope, mailScope] + calendarScopes + contactScopes + [filterScope]
}

/// Token endpoint response: https://developers.google.com/identity/protocols/oauth2/native-app
struct TokenResponse: Decodable, Sendable {
    var access_token: String?
    var expires_in: Int?
    var refresh_token: String?
    var id_token: String?
    var scope: String?
    var token_type: String?
    var error: String?
    var error_description: String?
    /// For example, invalid_rapt: the organization's policy requires signing in again.
    var error_subtype: String?
    /// Comes if access was granted for a limited time.
    var refresh_token_expires_in: Int?
}

/// A token endpoint refusal with an OAuth code (`invalid_grant`, `invalid_client`, ...).
struct TokenEndpointError: Error, Sendable, Equatable {
    var status: Int
    var code: String?
    var description: String?
    var isInvalidGrant: Bool { code == "invalid_grant" }
}

struct OAuthClient: Sendable {
    let config: GoogleOAuthConfig
    let transport: any HTTPTransport

    /// - Parameter loginHint: the address expected to sign in. Google then skips the account chooser, or fills in the
    ///   address if that account is not signed in in the browser.
    func authorizeURL(redirectURI: String, state: String, challenge: String, loginHint: String? = nil) -> URL {
        URLEncoding.url(GoogleEndpoints.authorize, query: [
            ("client_id", config.clientID),
            ("redirect_uri", redirectURI),
            ("response_type", "code"),
            ("scope", GoogleEndpoints.scopes.joined(separator: " ")),
            ("state", state),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
            // Google always issues a refresh token to installed apps; these two parameters are optional for
            // them and are a safeguard for a repeated sign-in when consent has already been given
            ("access_type", "offline"),
            // select_account asks for the chooser that login_hint is there to skip
            ("prompt", loginHint == nil ? "consent select_account" : "consent"),
        ] + (loginHint.map { [("login_hint", $0)] } ?? []))
    }

    func exchange(code: String, verifier: String, redirectURI: String) async throws -> TokenResponse {
        try await tokenRequest([
            ("code", code),
            ("code_verifier", verifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", redirectURI),
        ])
    }

    func refresh(refreshToken: String) async throws -> TokenResponse {
        try await tokenRequest([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
        ])
    }

    /// Token revocation; a refresh token revokes all of the app's access. Errors don't matter.
    func revoke(token: String) async {
        var request = URLRequest(url: URL(string: GoogleEndpoints.revoke)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(URLEncoding.form([("token", token)]).utf8)
        _ = try? await transport.send(request)
    }

    private func tokenRequest(_ fields: [(String, String)]) async throws -> TokenResponse {
        var body = [("client_id", config.clientID)]
        if let secret = config.clientSecret, !secret.isEmpty { body.append(("client_secret", secret)) }
        body += fields
        var request = URLRequest(url: URL(string: GoogleEndpoints.token)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(URLEncoding.form(body).utf8)

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            throw mapTransportError(error)
        }
        let json = try? JSONDecoder().decode(TokenResponse.self, from: data)
        guard (200..<300).contains(response.statusCode), let json, json.access_token != nil else {
            throw TokenEndpointError(status: response.statusCode, code: json?.error,
                                     description: json?.error_description)
        }
        return json
    }
}

enum IDToken {
    /// The address from id_token. We don't verify the signature: the token was received directly from Google
    /// over TLS (OpenID Connect Core 3.1.3.7 allows this for a token endpoint response).
    static func email(from idToken: String?) -> String? {
        guard let idToken else { return nil }
        let parts = idToken.split(separator: ".")
        guard parts.count >= 2, let payload = Base64URL.decode(String(parts[1])) else { return nil }
        struct Claims: Decodable {
            var email: String?
            var isUnverified: Bool
            enum Key: String, CodingKey { case email, email_verified }
            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: Key.self)
                email = try values.decodeIfPresent(String.self, forKey: .email)
                // In Google's documentation example this is the string "true", in the OpenID specification a
                // boolean
                isUnverified = (try? values.decode(Bool.self, forKey: .email_verified)) == false
                    || (try? values.decode(String.self, forKey: .email_verified)) == "false"
            }
        }
        guard let claims = try? JSONDecoder().decode(Claims.self, from: payload) else { return nil }
        if claims.isUnverified { return nil }
        let email = (claims.email ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return email.contains("@") ? email : nil
    }
}
