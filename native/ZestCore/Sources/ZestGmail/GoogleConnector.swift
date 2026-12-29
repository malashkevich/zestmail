import ZestAuth
import ZestCore
import Foundation

// The module's public contract. The signatures are agreed with the app; don't change them without need.

public struct GoogleOAuthConfig: Sendable, Equatable {
    public var clientID: String
    /// For a Desktop client Google issues a "secret" that is not a secret, and the documentation calls it
    /// optional. In practice, developers report that without it the code exchange answers "client_secret is
    /// missing", so it is worth setting. An iOS client has none.
    public var clientSecret: String?
    /// The exact redirect address on this computer, only for a Web application client, whose redirect addresses
    /// are listed in advance. nil means a random port on 127.0.0.1 (Desktop client).
    public var redirect: Redirect?

    public struct Redirect: Sendable, Equatable {
        public var port: UInt16
        /// Starts with "/".
        public var path: String
        public init(port: UInt16, path: String) { self.port = port; self.path = path }
    }

    public init(clientID: String, clientSecret: String? = nil, redirect: Redirect? = nil) {
        self.clientID = clientID; self.clientSecret = clientSecret; self.redirect = redirect
    }
}

/// Google sign-in (OAuth with PKCE, tokens in Keychain) and creation of `GmailBackend`. Any number of mailboxes,
/// each with its own tokens.
public final class GoogleConnector: BrowserSignInConnector {
    public let kind = "gmail"

    /// How long to wait for the user to finish signing in in the browser.
    static let defaultSignInTimeout: Duration = .seconds(300)

    let config: GoogleOAuthConfig
    let openURL: @Sendable (URL) -> Void
    let store: any TokenStore
    let transport: any HTTPTransport
    let signInTimeout: Duration
    let now: @Sendable () -> Date
    let pollInterval: TimeInterval
    let sleep: @Sendable (TimeInterval) async throws -> Void
    private let attempts = SignInAttempts()

    /// - Parameter openURL: opens the sign-in page in the browser (the app passes NSWorkspace.shared.open).
    /// - Parameter pollInterval: the pause between checks for new mail, seconds.
    public convenience init(config: GoogleOAuthConfig, pollInterval: TimeInterval = GmailBackend.defaultPollInterval,
                            openURL: @escaping @Sendable (URL) -> Void) {
        self.init(config: config, openURL: openURL, store: KeychainTokenStore(), transport: LoggingTransport(base: URLSessionTransport()),
                  pollInterval: pollInterval)
    }

    init(config: GoogleOAuthConfig, openURL: @escaping @Sendable (URL) -> Void,
         store: any TokenStore, transport: any HTTPTransport,
         signInTimeout: Duration = GoogleConnector.defaultSignInTimeout,
         pollInterval: TimeInterval = GmailBackend.defaultPollInterval,
         now: @escaping @Sendable () -> Date = Date.init,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.config = config
        self.openURL = openURL
        self.store = store
        self.transport = transport
        self.signInTimeout = signInTimeout
        self.pollInterval = pollInterval
        self.now = now
        self.sleep = sleep
    }

    private var client: OAuthClient { OAuthClient(config: config, transport: transport) }

    public func restore() async -> [ConnectedAccount] {
        var sessions: [StoredTokens] = []
        let unmoved = moveLegacyEntry()
        do {
            for email in try store.emails().sorted() {
                do {
                    if let stored = try store.load(email: email), Self.isUsable(stored) { sessions.append(stored) }
                } catch {
                    // Usually the user declined the Keychain request after a rebuild with a new signature. The
                    // other mailboxes must still open
                    GmailLog.failure("restore: can't read a saved session, \(GmailLog.name(error))")
                }
            }
        } catch {
            GmailLog.failure("restore: can't list saved sessions, \(GmailLog.name(error))")
        }
        if let unmoved, !sessions.contains(where: { Self.isSame($0.email, unmoved.email) }) { sessions.append(unmoved) }
        GmailLog.event("restore: saved sessions found: \(sessions.count)")
        return sessions.map(account(for:))
    }

    /// Moves the entry of the versions that knew one mailbox under its address. The old entry is deleted only
    /// after the new one is written. Returns the session if it could not be moved: it still works, and the next
    /// launch tries again.
    private func moveLegacyEntry() -> StoredTokens? {
        let legacy: StoredTokens
        do {
            guard let stored = try store.loadLegacy(), Self.isUsable(stored) else { return nil }
            legacy = stored
        } catch {
            GmailLog.failure("restore: can't read the old session entry, \(GmailLog.name(error))")
            return nil
        }
        do {
            // An entry under the address is newer: the user has signed in to this mailbox again since
            if try store.load(email: legacy.email) == nil { try store.save(legacy) }
        } catch {
            GmailLog.failure("restore: old session entry not moved, \(GmailLog.name(error))")
            return legacy
        }
        do {
            try store.deleteLegacy()
            GmailLog.event("restore: old session entry moved under its address")
        } catch {
            GmailLog.failure("restore: old session entry not deleted, \(GmailLog.name(error))")
        }
        return nil
    }

    private static func isUsable(_ stored: StoredTokens) -> Bool { !stored.refreshToken.isEmpty && !stored.email.isEmpty }
    private static func isSame(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    public func signIn() async throws -> ConnectedAccount { try await signIn(expecting: nil) }

    public func signIn(expecting email: String?) async throws -> ConnectedAccount {
        let attempt = attempts.begin()
        let hint = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let account = try await performSignIn(attempt, loginHint: hint?.isEmpty == false ? hint : nil)
            GmailLog.event("sign-in: done")
            return account
        } catch {
            GmailLog.failure("sign-in failed: \(Self.logReason(error))")
            throw error
        }
    }

    /// OAuth refusal texts are technical ("client_secret is missing.") and contain no mail. A Gmail refusal can
    /// contain an address, so only the kind of error: the reason is already in the request line.
    private static func logReason(_ error: any Error) -> String {
        switch error {
        case GoogleSignInError.gmailUnavailable: "Gmail refused access, see GET profile above"
        case let error as GoogleSignInError: String(describing: error)
        case let error as BackendError: String(describing: error)
        default: GmailLog.name(error)
        }
    }

    private static func signInError(_ error: any Error) -> any Error {
        switch error {
        case let LoopbackError.listenerFailed(reason): return GoogleSignInError.listenerFailed(reason)
        case let LoopbackError.portInUse(port): return GoogleSignInError.portInUse(port)
        case let LoopbackError.refused(code, _):
            GmailLog.failure("sign-in: Google returned error=\(code)")
            return GoogleSignInError.authorizationFailed(code)
        default: return error
        }
    }

    private func performSignIn(_ attempt: Int, loginHint: String?) async throws -> ConnectedAccount {
        let state = randomURLSafeString(bytes: 24)
        let pkce = PKCE.random()
        let receiver: LoopbackReceiver
        do {
            receiver = try await LoopbackReceiver.start(
                expectedState: state, fixed: config.redirect.map { LoopbackRedirect(port: $0.port, path: $0.path) },
                pages: LoopbackPages(success: "You’re signed in", cancelled: "Sign-in cancelled"),
                onStaleCallback: { GmailLog.event("sign-in: callback with a wrong state ignored") })
        } catch {
            throw Self.signInError(error)
        }
        defer { receiver.stop() }

        let redirectURI = receiver.redirectURI
        GmailLog.event("sign-in: listening on \(redirectURI), client secret \(config.clientSecret?.isEmpty == false ? "set" : "NOT set"), opening browser")
        openURL(client.authorizeURL(redirectURI: redirectURI, state: state, challenge: pkce.challenge, loginHint: loginHint))

        let timeout = signInTimeout
        let code = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                do { return try await receiver.waitForCode() } catch { throw Self.signInError(error) }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw GoogleSignInError.timedOut
            }
            defer { group.cancelAll() }
            guard let code = try await group.next() else { throw CancellationError() }
            return code
        }
        try Task.checkCancellation()
        GmailLog.event("sign-in: got authorization code, exchanging")

        let response: TokenResponse
        do {
            response = try await client.exchange(code: code, verifier: pkce.verifier, redirectURI: redirectURI)
        } catch let error as TokenEndpointError {
            throw GoogleSignInError.tokenExchangeFailed(error.description ?? error.code ?? "HTTP \(error.status)")
        }
        guard let accessToken = response.access_token else { throw GoogleSignInError.tokenExchangeFailed("no access token") }
        GmailLog.event("sign-in: tokens received, refresh token \(response.refresh_token?.isEmpty == false ? "yes" : "NO"), scopes: \(response.scope ?? "not listed")")
        if let lifetime = response.refresh_token_expires_in {
            GmailLog.event("sign-in: this session expires in \(lifetime) s, then sign-in is needed again")
        }
        // The user can untick access to mail; without it everything further would answer 403
        if let granted = response.scope, !granted.split(separator: " ").contains(Substring(GoogleEndpoints.mailScope)) {
            throw GoogleSignInError.mailAccessDenied
        }
        guard let refreshToken = response.refresh_token, !refreshToken.isEmpty else {
            throw GoogleSignInError.missingRefreshToken
        }
        let email = try await mailboxEmail(accessToken: accessToken, idToken: response.id_token)

        let stored = StoredTokens(
            email: email, refreshToken: refreshToken, accessToken: accessToken,
            expiresAt: now().addingTimeInterval(TimeInterval(max(60, response.expires_in ?? 3600))))
        try save(stored, attempt)
        return account(for: stored)
    }

    /// The tokens of an abandoned attempt are only forgotten, not revoked: revoking one takes away all of the app's
    /// access to the mailbox, including a session that is in use.
    private func save(_ tokens: StoredTokens, _ attempt: Int) throws {
        let previous = try? store.load(email: tokens.email)
        try attempts.commit(attempt, save: { try store.save(tokens) }, undo: {
            do {
                if let previous { try store.save(previous) } else { try store.delete(email: tokens.email) }
            } catch {
                GmailLog.failure("sign-in: tokens of a cancelled attempt not deleted, \(GmailLog.name(error))")
            }
        })
    }

    public func signOut(email: String) async {
        // The old entry may still be there if it could not be moved; left behind, it would bring the mailbox back
        let legacy = (try? store.loadLegacy()).flatMap { Self.isSame($0.email, email) ? $0 : nil }
        let stored = (try? store.load(email: email)) ?? legacy
        do {
            try store.delete(email: email)
            if legacy != nil { try store.deleteLegacy() }
            GmailLog.event("sign-out: saved session deleted")
        } catch {
            GmailLog.failure("sign-out: session not deleted, \(GmailLog.name(error))")
        }
        if let token = stored?.refreshToken ?? stored?.accessToken {
            await client.revoke(token: token)
        }
    }

    private func account(for stored: StoredTokens) -> ConnectedAccount {
        let tokens = TokenProvider(client: client, store: store, email: stored.email, initial: stored, now: now)
        let mail = GmailBackend(tokens: tokens, transport: transport, pollInterval: pollInterval, sleep: sleep)
        let people = GooglePeopleBackend(tokens: tokens, transport: transport, sleep: sleep)
        return ConnectedAccount(kind: kind, email: stored.email, backend: mail,
                                calendar: GoogleCalendarBackend(tokens: tokens, transport: transport, sleep: sleep),
                                identities: mail, profile: people, contacts: people, filters: mail)
    }

    /// The mailbox address, and at the same time a check that Gmail lets us in: otherwise an API that is not
    /// enabled or a domain ban would surface only after a "successful" sign-in. The address comes from
    /// id_token, the profile is the fallback.
    private func mailboxEmail(accessToken: String, idToken: String?) async throws -> String {
        let known = IDToken.email(from: idToken)
        var request = URLRequest(url: URL(string: GoogleEndpoints.gmail + "profile")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            let mapped = mapTransportError(error)
            // A network failure does not prevent sign-in if the address is already known
            if let known, !(mapped is CancellationError) { return known }
            throw mapped
        }
        let envelope = try? JSONDecoder().decode(GmailErrorEnvelope.self, from: data)
        if response.statusCode == 400 || (response.statusCode == 403 && envelope?.isRateLimit != true) {
            throw GoogleSignInError.gmailUnavailable(envelope?.error?.message ?? "HTTP \(response.statusCode)")
        }
        if let known { return known }
        guard (200..<300).contains(response.statusCode),
              let profile = try? JSONDecoder().decode(GmailProfile.self, from: data),
              profile.emailAddress.contains("@") else {
            throw GoogleSignInError.missingEmail
        }
        return profile.emailAddress.lowercased()
    }
}
