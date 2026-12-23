import Synchronization

/// Decides whether the credentials of a sign-in may stay saved. A connector has one of these: the newest attempt
/// supersedes all earlier ones, and an attempt that was cancelled or superseded leaves nothing behind.
package final class SignInAttempts: Sendable {
    private let latest = Mutex(0)
    /// Separate from `latest`: Keychain can wait for the user, and starting an attempt must not wait for Keychain.
    private let saving = Mutex(())

    package init() {}

    /// Starts an attempt. Returns its number.
    package func begin() -> Int { latest.withLock { $0 += 1; return $0 } }

    /// Runs `save` if the attempt is still wanted, otherwise throws `CancellationError`. If it stopped being wanted
    /// during `save`, calls `undo` and throws too.
    package func commit(_ attempt: Int, save: () throws -> Void, undo: () -> Void) throws {
        try saving.withLock { _ in
            try check(attempt)
            try save()
            do { try check(attempt) } catch {
                undo()
                throw error
            }
        }
    }

    private func check(_ attempt: Int) throws {
        try Task.checkCancellation()
        guard latest.withLock({ $0 }) == attempt else { throw CancellationError() }
    }
}
