import ZestAuth
import Foundation

/// Asking the user to approve the connection. Returns the code and the redirect address it was issued for.
struct HubspotAuthorizer: Sendable {
    var authorize: @Sendable (_ config: HubspotConfig) async throws -> (code: String, redirectURI: String)

    static func url(clientID: String, redirectURI: String, state: String, scopes: [String] = HubspotConfig.scopes) -> URL {
        URLEncoding.url(HubspotEndpoints.authorize, query: [
            ("client_id", clientID), ("redirect_uri", redirectURI), ("scope", scopes.joined(separator: " ")), ("state", state),
        ])
    }

    /// Through the browser and the redirect address registered in the HubSpot app.
    static func browser(redirect: LoopbackRedirect = HubspotConfig.redirect, timeout: Duration = .seconds(300),
                        openURL: @escaping @Sendable (URL) -> Void) -> HubspotAuthorizer {
        HubspotAuthorizer { config in
            let state = randomURLSafeString(bytes: 24)
            let receiver: LoopbackReceiver
            do {
                receiver = try await LoopbackReceiver.start(
                    expectedState: state, fixed: redirect,
                    pages: LoopbackPages(success: "HubSpot is connected", cancelled: "Connecting HubSpot was cancelled"),
                    onStaleCallback: { HubspotLog.event("connect: callback with a wrong state ignored") })
            } catch let LoopbackError.listenerFailed(reason) {
                throw HubspotError.portBusy(reason)
            } catch let LoopbackError.portInUse(port) {
                throw HubspotError.portBusy("port \(port) is in use")
            }
            defer { receiver.stop() }
            let redirectURI = receiver.redirectURI
            HubspotLog.event("connect: listening on \(redirectURI), opening browser")
            openURL(url(clientID: config.clientID, redirectURI: redirectURI, state: state))
            let code = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    do {
                        return try await receiver.waitForCode()
                    } catch let LoopbackError.refused(code, description) {
                        HubspotLog.failure("connect: HubSpot returned error=\(code)")
                        throw HubspotError.refused(description?.split(separator: "\n").first.map(String.init) ?? code)
                    } catch let LoopbackError.listenerFailed(reason) {
                        throw HubspotError.portBusy(reason)
                    }
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw HubspotError.timedOut
                }
                defer { group.cancelAll() }
                guard let code = try await group.next() else { throw CancellationError() }
                return code
            }
            return (code, redirectURI)
        }
    }
}
