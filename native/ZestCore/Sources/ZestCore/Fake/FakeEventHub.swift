import Foundation
import Synchronization

/// Delivers events to subscribers. Separate from the actor so that `events()` subscribes at once, without
/// hopping to the actor: an event that happens right after the call is not lost.
final class FakeEventHub: Sendable {
    private let listeners = Mutex<[UUID: AsyncStream<BackendEvent>.Continuation]>([:])

    /// The backend is gone, so the streams finish.
    deinit {
        for continuation in listeners.withLock({ Array($0.values) }) { continuation.finish() }
    }

    var count: Int { listeners.withLock { $0.count } }

    func subscribe() -> AsyncStream<BackendEvent> {
        AsyncStream { continuation in
            let id = UUID()
            // Fires both when the reading task is cancelled and when the stream is simply released.
            continuation.onTermination = { [weak self] _ in
                self?.listeners.withLock { _ = $0.removeValue(forKey: id) }
            }
            listeners.withLock { $0[id] = continuation }
        }
    }

    func emit(_ event: BackendEvent) {
        // yield is outside the lock: it can call onTermination.
        for continuation in listeners.withLock({ Array($0.values) }) { continuation.yield(event) }
    }
}
