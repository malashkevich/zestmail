import ZestCore
import ZestStore

extension SyncEngine {
    /// Downloads the headers of the thread's messages the database doesn't have: the user's own replies when Sent was
    /// never opened, messages older than the loaded pages. The result is in `Store.conversation(_:including:)`.
    ///
    /// Without server threads there is nothing to ask: the thread is what the database has. There are no automatic
    /// retries.
    public func loadThread(_ thread: ThreadID) async throws {
        guard capabilities.serverThreads, let remote = try await store.remoteID(of: thread, account: account) else { return }
        do {
            let ids = try await call { [backend] in try await backend.messages(inThread: remote) }
            _ = try await receive(ids)
        } catch BackendError.notFound {
            // Deleted on the server; synchronization will bring that.
        }
    }
}
