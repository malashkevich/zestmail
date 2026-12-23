import ZestCore
import Foundation

/// Provides a valid access token. Refreshes it in advance and after a 401; simultaneous requests wait for one
/// refresh (single flight). Serves one mailbox and touches only its entry in the store.
actor TokenProvider {
    /// Refresh if less than this is left before expiry.
    static let earlyRefresh: TimeInterval = 120

    private let client: OAuthClient
    private let store: any TokenStore
    private let email: String
    private let now: @Sendable () -> Date
    private var tokens: StoredTokens?
    private var refreshing: Task<StoredTokens, any Error>?

    init(client: OAuthClient, store: any TokenStore, email: String, initial: StoredTokens? = nil,
         now: @escaping @Sendable () -> Date = Date.init) {
        self.client = client
        self.store = store
        self.email = email
        self.tokens = initial
        self.now = now
    }

    func accessToken() async throws -> String {
        let current = try currentTokens()
        if let token = usableToken(current) { return token }
        return try await refresh()
    }

    /// The server rejected `rejected`. If others have already refreshed the token, return the new one,
    /// otherwise refresh.
    func tokenRejected(_ rejected: String) async throws -> String {
        let current = try currentTokens()
        if let token = usableToken(current), token != rejected { return token }
        return try await refresh()
    }

    private func usableToken(_ tokens: StoredTokens) -> String? {
        guard let token = tokens.accessToken, let expiresAt = tokens.expiresAt,
              expiresAt.timeIntervalSince(now()) > Self.earlyRefresh else { return nil }
        return token
    }

    private func currentTokens() throws -> StoredTokens {
        if let tokens { return tokens }
        if let loaded = try? store.load(email: email) {
            tokens = loaded
            return loaded
        }
        throw BackendError.authenticationRequired
    }

    private func refresh() async throws -> String {
        if let running = refreshing {
            return try await running.value.accessToken ?? ""
        }
        let previous = try currentTokens()
        GmailLog.event("access token: refreshing")
        let task = Task<StoredTokens, any Error> { [client, store, email, now] in
            // While the request was on its way, the user may have signed out or signed in to this mailbox again:
            // don't touch the new session's entry
            func ownsStore() -> Bool {
                guard let stored = try? store.load(email: email) else { return false }
                return stored.refreshToken == previous.refreshToken
            }
            do {
                let response = try await client.refresh(refreshToken: previous.refreshToken)
                var next = previous
                next.accessToken = response.access_token
                next.expiresAt = now().addingTimeInterval(TimeInterval(max(60, response.expires_in ?? 3600)))
                // Google usually does not change the refresh token, but if it sent a new one, take it
                if let rotated = response.refresh_token, !rotated.isEmpty { next.refreshToken = rotated }
                if ownsStore() {
                    do { try store.save(next) } catch { GmailLog.failure("access token: not saved, \(GmailLog.name(error))") }
                }
                GmailLog.event("access token: refreshed, valid for \(response.expires_in ?? 0) s")
                return next
            } catch let error as TokenEndpointError {
                GmailLog.failure("access token: refresh refused, HTTP \(error.status) \(error.code ?? "-"): \(error.description ?? "-")")
                if error.isInvalidGrant {
                    // Access revoked, password changed or token expired: a new sign-in is needed
                    if ownsStore() { try? store.delete(email: email) }
                    throw BackendError.authenticationRequired
                }
                if error.status == 429 { throw BackendError.rateLimited(retryAfter: nil) }
                // Other refusals (admin_policy_enforced, invalid_client…) are not cured by retrying, and Google
                // will show the reason on the sign-in page. They must not be returned as server(4xx): the
                // engine would decide that the server rejected the cursor or the action itself, and would
                // rebuild the mailbox or roll the action back. Keep the token: the administrator may restore
                // access.
                if (400..<500).contains(error.status) { throw BackendError.authenticationRequired }
                throw BackendError.server(status: error.status, message: error.code ?? "token refresh failed")
            }
        }
        refreshing = task
        defer { refreshing = nil }
        do {
            let next = try await task.value
            tokens = next
            return next.accessToken ?? ""
        } catch BackendError.authenticationRequired {
            tokens = nil
            throw BackendError.authenticationRequired
        }
    }
}
