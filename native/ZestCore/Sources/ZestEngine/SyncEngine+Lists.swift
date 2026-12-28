import Foundation
import ZestCore
import ZestMime
import ZestStore

// Looking for mailing lists in the mail that came before the app asked for `RemoteHeader.list`. How far it has got is in
// `Store.listCoverage(of:)`. New mail needs none of this.
extension SyncEngine {
    func scheduleListCheck() {
        guard isRunning, listsTask == nil else { return }
        listsTask = Task(priority: .utility) {
            await examineDownloadedLists()
            await examineListsOnServer()
            listsTask = nil
        }
    }

    /// The source is on this Mac: only its header is read.
    private func examineDownloadedLists() async {
        while !Task.isCancelled,
              let batch = try? await store.messagesWithoutListCheck(account: account, downloaded: true, except: listsSkip, limit: 100), !batch.isEmpty {
            let found = await Self.lists(in: batch)
            listsSkip.formUnion(batch.map(\.id).filter { found[$0] == nil })
            do { try await store.saveListHeaders(found, account: account) } catch { return }
        }
    }

    @concurrent
    private static func lists(in batch: [Store.ListTarget]) async -> [MessageID: ListHeaders] {
        var found: [MessageID: ListHeaders] = [:]
        for target in batch {
            guard let raw = target.file.flatMap({ try? Data(contentsOf: $0, options: .mappedIfSafe) }) else { continue }
            found[target.id] = ListHeaders(MessageHeaders(raw: raw))
        }
        return found
    }

    private func examineListsOnServer() async {
        let limit = capabilities.listHeaderBatch
        guard limit > 0 else { return }
        while !Task.isCancelled {
            // What the user is waiting for goes first, then bodies in advance: they share the server's quota, and a body
            // tells about the list too.
            while userLoads > 0 || isPrefetching, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard let batch = try? await store.messagesWithoutListCheck(account: account, downloaded: false, except: listsSkip, limit: limit),
                  !batch.isEmpty else { return }
            let ids = batch.compactMap(\.remoteID)
            do {
                let lists = try await call { [backend] in try await backend.fetchListHeaders(ids) }
                var found: [MessageID: ListHeaders] = [:]
                for target in batch { found[target.id] = target.remoteID.flatMap { lists[$0] } }
                // Moved or deleted meanwhile: the synchronization will tell.
                listsSkip.formUnion(batch.map(\.id).filter { found[$0] == nil })
                try await store.saveListHeaders(found, account: account)
            } catch {
                switch Failure(error) {
                case .permanent: listsSkip.formUnion(batch.map(\.id))
                // The next successful synchronization starts this again.
                case .offline, .rateLimited, .authentication, .cancelled, .transient: return
                }
            }
            guard (try? await Task.sleep(for: configuration.listHeaderPause)) != nil else { return }
        }
    }
}

extension ListHeaders {
    init(_ headers: MessageHeaders) { self.init { headers[$0] } }
}
