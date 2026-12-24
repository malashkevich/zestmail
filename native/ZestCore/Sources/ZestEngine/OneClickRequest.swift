import Foundation

/// The request of RFC 8058: a POST that tells the sender's server to unsubscribe the address the link belongs to.
///
/// Nothing but the link identifies the user: no cookies, no stored passwords, no cache. By the RFC the server must not
/// redirect; many do after the work is done, so a redirect to another HTTPS address is followed, and any other is an error.
public enum OneClickRequest {
    public enum Failure: Error, Sendable, Equatable {
        case notSecure
        case refused(status: Int)
        /// To an address that is not HTTPS.
        case redirected
    }

    public static func send(to url: URL) async throws {
        try await send(to: url, protocols: [])
    }

    /// - Parameter protocols: stand in for the network in tests.
    static func send(to url: URL, protocols: [AnyClass]) async throws {
        guard isSecure(url) else { throw Failure.notSecure }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        if !protocols.isEmpty { configuration.protocolClasses = protocols }
        let guardian = RedirectGuard()
        let session = URLSession(configuration: configuration, delegate: guardian, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request(to: url))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (300..<400).contains(status) { throw Failure.redirected }
        guard (200..<300).contains(status) else { throw Failure.refused(status: status) }
    }

    static func request(to url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.httpBody = Data("List-Unsubscribe=One-Click".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // Otherwise the versions of the app and of macOS would be here.
        request.setValue("ZestMail", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func isSecure(_ url: URL) -> Bool { url.scheme?.lowercased() == "https" && url.host()?.isEmpty == false }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            request.url.map(OneClickRequest.isSecure) == true ? request : nil
        }
    }
}

extension OneClickRequest.Failure: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notSecure, .redirected: "The sender’s unsubscribe link isn’t secure."
        case .refused(let status): "The sender’s server refused the request (error \(status))."
        }
    }
}
