import Foundation
import Synchronization

/// Stands in for the senders' servers in the demo: the requests to unsubscribe stay on this Mac.
final class DemoUnsubscribe: Sendable {
    private let state = Mutex<(requests: [URL], failure: (any Error & Sendable)?)>(([], nil))

    var requests: [URL] { state.withLock { $0.requests } }
    func fail(with error: (any Error & Sendable)?) { state.withLock { $0.failure = error } }

    func send(_ url: URL) async throws {
        try await Task.sleep(for: .milliseconds(400))
        let failure = state.withLock { state in
            state.requests.append(url)
            return state.failure
        }
        if let failure { throw failure }
    }
}
