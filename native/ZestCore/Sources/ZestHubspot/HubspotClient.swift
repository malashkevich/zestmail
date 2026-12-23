import ZestAuth
import Foundation
import os

/// Calls HubSpot's API with a working token: renewed shortly before it expires, and once more when HubSpot says 401
/// anyway. A 429 is waited out a couple of times before giving up.
struct HubspotClient: Sendable {
    enum Method: String, Sendable { case get = "GET", post = "POST", put = "PUT", delete = "DELETE" }

    /// Renew this long before the access token expires (HubSpot's last 30 minutes).
    static let early: TimeInterval = 5 * 60
    /// Waiting out a 429 at most this long at a time, and this many times.
    static let maxWait: TimeInterval = 10
    static let maxRateRetries = 2

    var transport: any HTTPTransport
    var load: @Sendable () async throws -> HubspotConnection?
    /// Renews and saves the tokens; throws `HubspotError.needsReconnect` when HubSpot refuses.
    var renew: @Sendable (HubspotConnection) async throws -> HubspotConnection
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    /// The body of the response. Empty for 204.
    @discardableResult
    func send(_ method: Method = .get, _ path: String, query: [(String, String)] = [], body: Data? = nil) async throws -> Data {
        // The token goes nowhere but HubSpot's API.
        guard path.hasPrefix("/"), !path.hasPrefix("//"),
              let url = URL(string: HubspotEndpoints.api + path + (query.isEmpty ? "" : "?" + URLEncoding.form(query))),
              url.host() == "api.hubapi.com" else { throw HubspotError.api(status: 400, message: "Only HubSpot’s API can be called with its token.") }
        guard var current = try await load() else { throw HubspotError.notConnected }
        if current.needsReconnect { throw HubspotError.needsReconnect }
        if current.expiresAt.timeIntervalSince(now()) <= Self.early { current = try await renew(current) }

        var renewed = false, attempt = 0
        while true {
            var request = URLRequest(url: url)
            request.httpMethod = method.rawValue
            request.setValue("Bearer \(current.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
            }
            let (data, response) = try await transport.send(request)
            HubspotLog.exchange(method.rawValue, path, response.statusCode)
            switch response.statusCode {
            case 200..<300:
                return data
            case 401:
                // Expired early, or revoked: one renewal tells which.
                if renewed { throw HubspotError.needsReconnect }
                renewed = true
                current = try await renew(current)
            case 429 where attempt < Self.maxRateRetries:
                let asked = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init) ?? 0
                try await sleep(min(asked > 0 ? asked : TimeInterval(attempt + 1), Self.maxWait))
                attempt += 1
            default:
                struct Failure: Decodable { var message: String?; var category: String? }
                let failure = try? JSONDecoder().decode(Failure.self, from: data)
                throw HubspotError.api(status: response.statusCode, message: failure?.message ?? "HubSpot answered \(response.statusCode)",
                                       category: failure?.category)
            }
        }
    }
}

/// `log stream --predicate 'subsystem == "app.zestmail.mac"'`. Never tokens, addresses, names or HubSpot's messages.
enum HubspotLog {
    private static let logger = Logger(subsystem: "app.zestmail.mac", category: "hubspot")

    static func event(_ message: String) { logger.notice("\(message, privacy: .public)") }
    static func failure(_ message: String) { logger.error("\(message, privacy: .public)") }

    static func exchange(_ method: String, _ path: String, _ status: Int) {
        let line = "\(method) \(redacted(path)) → \(status)"
        if status >= 400, status != 404 { failure(line) } else { event(line) }
    }

    /// A contact is read by address, and the address is in the path.
    static func redacted(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.contains("@") || $0.contains("%40") ? "…" : String($0) }.joined(separator: "/")
    }
}
