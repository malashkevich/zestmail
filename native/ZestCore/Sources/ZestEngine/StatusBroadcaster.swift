import Foundation
import Synchronization

/// The latest status and its subscribers. A new subscriber gets the current value at once.
final class StatusBroadcaster: Sendable {
    private struct State {
        var status = EngineStatus()
        var listeners: [UUID: AsyncStream<EngineStatus>.Continuation] = [:]
    }
    private let state = Mutex(State())

    deinit {
        for listener in state.withLock({ Array($0.listeners.values) }) { listener.finish() }
    }

    var current: EngineStatus { state.withLock { $0.status } }

    /// Called only from the engine actor, so the order of notifications matches the order of changes even
    /// though yield runs outside the lock (inside it could call onTermination and take the lock again).
    func update(_ change: (inout EngineStatus) -> Void) {
        let (status, listeners) = state.withLock { state -> (EngineStatus, [AsyncStream<EngineStatus>.Continuation]) in
            let old = state.status
            change(&state.status)
            return (state.status, state.status == old ? [] : Array(state.listeners.values))
        }
        for listener in listeners { listener.yield(status) }
    }

    func subscribe() -> AsyncStream<EngineStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: EngineStatus.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
        }
        // Nobody has the stream yet, so yield under the lock is safe here, and a change between it and the
        // subscription is not lost.
        state.withLock { state in
            continuation.yield(state.status)
            state.listeners[id] = continuation
        }
        return stream
    }
}
