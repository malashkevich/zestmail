import Foundation
import Synchronization
import ZestStore

/// Announces new mail. Unlike the status, nothing is skipped and nothing is repeated: a subscriber gets only what
/// arrived after it subscribed.
final class NewMailBroadcaster: Sendable {
    private let listeners = Mutex<[UUID: AsyncStream<[MessageID]>.Continuation]>([:])

    deinit {
        for listener in listeners.withLock({ Array($0.values) }) { listener.finish() }
    }

    func announce(_ ids: [MessageID]) {
        guard !ids.isEmpty else { return }
        for listener in listeners.withLock({ Array($0.values) }) { listener.yield(ids) }
    }

    func subscribe() -> AsyncStream<[MessageID]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [MessageID].self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.listeners.withLock { _ = $0.removeValue(forKey: id) }
        }
        listeners.withLock { $0[id] = continuation }
        return stream
    }
}
