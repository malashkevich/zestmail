import ZestAuth
import Foundation
import os

/// The module's log: `log stream --predicate 'subsystem == "app.zestmail.mac"'`.
///
/// We write at the notice and error levels: `log stream` without flags does not show info and debug. Everything
/// that gets here is openly visible, so never pass tokens, codes, state, query texts, subjects, addresses or
/// Gmail error messages (they can contain addresses), only codes, numbers and ids.
enum GmailLog {
    private static let logger = Logger(subsystem: "app.zestmail.mac", category: "gmail")

    static func event(_ message: String) { logger.notice("\(message, privacy: .public)") }
    static func failure(_ message: String) { logger.error("\(message, privacy: .public)") }

    /// The type and code of an error without its text.
    static func name(_ error: any Error) -> String {
        switch error {
        case is CancellationError: "cancelled"
        case let error as URLError: "URLError \(error.code.rawValue)"
        case let error as KeychainError: "Keychain \(error.status)"
        default: String(describing: type(of: error))
        }
    }

    /// The place in the response that failed to parse, without values.
    static func describe(_ error: DecodingError) -> String {
        let (kind, context): (String, DecodingError.Context) = switch error {
        case .typeMismatch(_, let context): ("type mismatch", context)
        case .valueNotFound(_, let context): ("missing value", context)
        case .keyNotFound(let key, let context): ("missing key \(key.stringValue)", context)
        case .dataCorrupted(let context): ("not JSON", context)
        @unknown default: ("unknown", .init(codingPath: [], debugDescription: ""))
        }
        let path = context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        return "\(kind) at \(path.isEmpty ? "top level" : path)"
    }
}

/// One HTTP exchange in the log.
struct HTTPLogEntry: Sendable, Equatable {
    var text: String
    var isFailure: Bool

    /// Parameters whose values are never message content.
    private static let safeParameters: Set<String> = ["format", "labelIds", "maxResults", "startHistoryId", "includeSpamTrash",
                                                       "conferenceDataVersion", "sendUpdates", "showDeleted", "supportsAttachments"]
    /// Long and always the same, so not logged at all.
    private static let noise: Set<String> = ["metadataHeaders", "historyTypes"]

    static func target(_ request: URLRequest) -> String {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "?" }
        var path = components.path
        if let range = path.range(of: "/gmail/v1/users/me/") { path = String(path[range.upperBound...]) }
        // The id of a calendar is usually an address, and the id of an imported event can hold one in encoded form.
        // Split before decoding: a slash inside an id must not let the rest of it through.
        if let range = components.percentEncodedPath.range(of: "/calendar/v3/") {
            var parts = components.percentEncodedPath[range.upperBound...].split(separator: "/").map(String.init)
            if parts.first == "calendars" { for index in [1, 3] where index < parts.count { parts[index] = "…" } }
            path = "calendar/" + parts.joined(separator: "/")
        }
        let query = (components.queryItems ?? []).filter { !noise.contains($0.name) }
            .map { "\($0.name)=\(safeParameters.contains($0.name) ? $0.value ?? "" : "…")" }
        return "\(request.httpMethod ?? "GET") \(path)" + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
    }

    init(_ request: URLRequest, status: Int, body: Data, duration: Duration) {
        var text = "\(Self.target(request)) → \(status) \(Self.milliseconds(duration)) \(body.count) B"
        if !(200..<300).contains(status) {
            let reasons = Self.reasons(body)
            text += " " + (reasons.isEmpty ? "(no Google error in the body)" : reasons.joined(separator: "/"))
        }
        self.text = text
        // 404 is an ordinary response: the message is gone or the cursor is stale
        isFailure = status >= 400 && status != 404
    }

    init(_ request: URLRequest, error: any Error, duration: Duration) {
        text = "\(Self.target(request)) → \(GmailLog.name(error)) \(Self.milliseconds(duration))"
        isFailure = !(error is CancellationError) && (error as? URLError)?.code != .cancelled
    }

    /// status and reason from a Gmail error, or error and error_subtype from an OAuth error. The message text
    /// is not taken.
    private static func reasons(_ body: Data) -> [String] {
        if let error = (try? JSONDecoder().decode(GmailErrorEnvelope.self, from: body))?.error {
            let all = [error.status] + (error.errors ?? []).map(\.reason) + (error.details ?? []).map(\.reason)
            return all.compactMap { $0 }
        }
        if let error = try? JSONDecoder().decode(TokenResponse.self, from: body) {
            return [error.error, error.error_subtype].compactMap { $0 }
        }
        return []
    }

    private static func milliseconds(_ duration: Duration) -> String {
        "\(Int((duration / .milliseconds(1)).rounded())) ms"
    }
}

/// Logs every exchange, both with Gmail and with the token server.
struct LoggingTransport: HTTPTransport {
    let base: any HTTPTransport
    var log: @Sendable (HTTPLogEntry) -> Void = { entry in
        if entry.isFailure { GmailLog.failure(entry.text) } else { GmailLog.event(entry.text) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let clock = ContinuousClock(), started = clock.now
        do {
            let (data, response) = try await base.send(request)
            log(HTTPLogEntry(request, status: response.statusCode, body: data, duration: clock.now - started))
            return (data, response)
        } catch {
            log(HTTPLogEntry(request, error: error, duration: clock.now - started))
            throw error
        }
    }
}
