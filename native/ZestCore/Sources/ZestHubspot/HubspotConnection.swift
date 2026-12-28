import ZestAuth
import Foundation

// The connection itself: the app's settings, tokens and scopes. A port of server/utils/hubspot-client.ts.

public struct HubspotConfig: Sendable, Equatable {
    public var clientID: String
    public var clientSecret: String

    public init(clientID: String, clientSecret: String) { self.clientID = clientID; self.clientSecret = clientSecret }

    /// Registered in the HubSpot app. The port is an uncommon one on purpose: development servers take 3000.
    static let redirect = LoopbackRedirect(port: 47813, path: "/api/hubspot/callback")

    /// What the app asks for. They have to match requiredScopes in the HubSpot app's config, or HubSpot refuses the
    /// connection. Writing contacts is for "Create Contact" only.
    static let scopes = [
        "oauth",
        "crm.objects.contacts.read",
        "crm.objects.contacts.write",
        "crm.objects.companies.read",
        "crm.objects.deals.read",
        "crm.objects.owners.read",
        // Logging mail: HubSpot's scope to read and manage one-to-one email records. crm.objects.emails.write isn't
        // open to apps without HubSpot's approval.
        "sales-email-read",
    ]
}

enum HubspotEndpoints {
    static let authorize = "https://app.hubspot.com/oauth/authorize"
    static let api = "https://api.hubapi.com"
    /// HubSpot names the versions of its API by date and supports each for 18 months. The numbered ones (v3, v4) end in 2027.
    static let version = "2026-09"
    static let token = URL(string: "\(api)/oauth/\(version)/token")!
    static let introspect = URL(string: "\(api)/oauth/\(version)/token/introspect")!
    /// Paths under `api`.
    static let objects = "/crm/objects/\(version)"
    static let owners = "/crm/owners/\(version)"
    static let pipelines = "/crm/pipelines/\(version)"
}

public enum HubspotError: Error, Sendable, Equatable, LocalizedError {
    case notConnected
    /// HubSpot won't take this connection any more: it has to be made again.
    case needsReconnect
    /// HubSpot answered a request with an error.
    case api(status: Int, message: String, category: String? = nil)
    case timedOut
    case portBusy(String)
    /// HubSpot refused to connect or to issue tokens.
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: "Connect HubSpot first."
        case .needsReconnect: "HubSpot needs to be connected again."
        // HubSpot's own refusals explain themselves; its outages don't.
        case let .api(status, message, _): status == 429 || status >= 500 ? "HubSpot isn’t answering right now. Try again in a moment." : message
        case .timedOut: "HubSpot didn’t answer in time. Try again."
        case .portBusy: "Couldn’t wait for HubSpot’s answer: another app is using port \(HubspotConfig.redirect.port). Quit it and try again."
        case let .refused(reason): "HubSpot said: \(reason)"
        }
    }
}

struct HubspotConnection: Codable, Sendable, Equatable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var portalID: Int
    var hubDomain: String?
    /// The HubSpot user's email.
    var user: String?
    /// HubSpot refused the tokens: kept only to say so.
    var needsReconnect = false
    /// What HubSpot granted when it was connected.
    var scopes: [String]?

    /// Scopes the app now asks for that this connection wasn't given.
    func missingScopes(_ wanted: [String] = HubspotConfig.scopes) -> [String] {
        wanted.filter { !(scopes ?? []).contains($0) }
    }
}

struct HubspotTokenResponse: Decodable, Sendable {
    var access_token: String?
    var refresh_token: String?
    var expires_in: Double?
    var hub_id: Int?
    var scopes: [String]?
    var status: String?
    var message: String?
    var error: String?
    var error_description: String?

    struct Tokens: Equatable { var access: String, refresh: String, expiresAt: Date }

    /// HubSpot keeps the refresh token when renewing, so the previous one stays when none came.
    func tokens(previousRefresh: String? = nil, now: Date) throws -> Tokens {
        guard let access_token, !access_token.isEmpty else { throw HubspotError.refused("no access token") }
        guard let refresh = (refresh_token?.isEmpty == false ? refresh_token : nil) ?? previousRefresh else {
            throw HubspotError.refused("no refresh token")
        }
        return Tokens(access: access_token, refresh: refresh, expiresAt: now.addingTimeInterval(max(60, expires_in ?? 1800)))
    }

    /// A refused renewal means the connection is gone; anything else may pass.
    func isRefusedGrant(status code: Int) -> Bool {
        if code == 401 { return true }
        guard code == 400 else { return false }
        // BAD_REFRESH_TOKEN, invalid_grant…: the token was revoked or the app uninstalled.
        return "\(error ?? "") \(status ?? "")".lowercased().contains(/invalid_grant|refresh_token|bad_refresh|expired/)
    }
}

/// Where a mailbox's connection is kept.
protocol HubspotConnectionStore: Sendable {
    func load() throws -> HubspotConnection?
    func save(_ connection: HubspotConnection) throws
    func delete() throws
}

struct KeychainHubspotStore: HubspotConnectionStore {
    private let item: KeychainItem

    /// Each mailbox connects on its own.
    init(mailbox: String) {
        item = KeychainItem(service: "app.zestmail.hubspot", account: mailbox.lowercased(), label: "ZestMail Mail — HubSpot")
    }

    func load() throws -> HubspotConnection? {
        try item.load().flatMap { try? JSONDecoder().decode(HubspotConnection.self, from: $0) }
    }
    func save(_ connection: HubspotConnection) throws { try item.save(JSONEncoder().encode(connection)) }
    func delete() throws { try item.delete() }
}
