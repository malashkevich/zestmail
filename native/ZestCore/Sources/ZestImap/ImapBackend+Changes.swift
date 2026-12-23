import Foundation
import ZestCore

// Synchronization of one folder. The cheapest way the server offers is chosen when the cursor is created, see
// `FolderCursor`. Deleted-but-not-expunged messages (\Deleted) are treated as gone everywhere.

extension ImapBackend {
    /// More deletions than this at once are easier to reconcile by reading the folder again.
    private static let maxRemovals = 20_000

    public func changes(in scope: SyncScope, since cursor: SyncCursor?, limit: Int) async throws -> ChangeBatch {
        guard case .mailbox(let mailbox) = scope else {
            throw BackendError.server(status: 400, message: "IMAP synchronizes folders, not the whole account")
        }
        var known: FolderCursor?
        if let cursor {
            guard let decoded = FolderCursor(cursor), decoded.folder == mailbox.rawValue else {
                throw BackendError.server(status: 400, message: "Invalid cursor")
            }
            known = decoded
        }
        return try await reportingErrors { [known] in
            try await self.connections.background.run { work in
                guard let folder = try await self.folder(mailbox.rawValue, work) else { throw BackendError.notFound }
                if folder.isMissing { return ChangeBatch(nextCursor: FolderCursor(folder: folder.path, validity: 0).syncCursor) }
                guard let known, let cursor else { return ChangeBatch(nextCursor: try await self.baseline(folder.path, work).syncCursor) }
                guard let difference = try await self.difference(since: known, work) else {
                    ImapLog.event("changes: cursor is stale, the folder will be read again")
                    return ChangeBatch(nextCursor: cursor, resetRequired: true)
                }
                return try await self.batch(difference, limit: max(1, limit), work)
            }
        }
    }

    private struct Difference: Sendable {
        /// The state after the changes; the messages to deliver are in `pending`.
        var next: FolderCursor
        var removed = IndexSet()
    }

    /// The present state of the folder.
    private func baseline(_ path: String, _ work: ImapWork) async throws -> FolderCursor {
        let selection = try await work.reopen(path)
        var cursor = FolderCursor(folder: path, validity: selection.uidValidity)
        cursor.modSeq = work.session.features.condStore ? selection.modSeq : nil
        if cursor.modSeq != nil, work.session.features.qresync { return cursor }
        cursor.uids = try await uids(.undeleted, selection, work)
        if cursor.modSeq == nil { try await readFlags(into: &cursor, selection, work) }
        return cursor
    }

    private func uids(_ query: ImapSearch, _ selection: ImapSelection, _ work: ImapWork) async throws -> IndexSet {
        // Not all servers like a search in an empty folder
        selection.messages == 0 ? IndexSet() : try await work.session.search(query)
    }

    /// Three short searches instead of the flags of every message.
    private func readFlags(into cursor: inout FolderCursor, _ selection: ImapSelection, _ work: ImapWork) async throws {
        cursor.unseen = try await uids(.unseen, selection, work)
        cursor.flagged = try await uids(.flagged, selection, work)
        cursor.answered = try await uids(.answered, selection, work)
    }

    /// nil: the cursor is stale.
    private func difference(since known: FolderCursor, _ work: ImapWork) async throws -> Difference? {
        let path = known.folder, features = work.session.features
        var next = known

        if !known.pending.isEmpty {
            // The rest of the previous batch first; what has happened since comes after it
            guard try await work.open(path).uidValidity == known.validity else { return nil }
            return Difference(next: next)
        }

        // The folder did not exist when the cursor was made: everything in it is new
        if known.validity == 0 {
            next = try await baseline(path, work)
            let selection = try await work.open(path)
            next.pending = try await uids(.undeleted, selection, work)
            return Difference(next: next)
        }

        if let modSeq = known.modSeq, known.uids == nil {
            guard features.qresync else { return nil }
            let result = try await work.resync(path, uidValidity: known.validity, modSeq: modSeq)
            guard result.selection.uidValidity == known.validity, let checkpoint = result.selection.modSeq,
                  result.vanished.count <= Self.maxRemovals else { return nil }
            next.modSeq = checkpoint
            let deleted = IndexSet(result.changed.filter { $0.value.contains(.deleted) }.keys)
            next.pending = IndexSet(result.changed.keys).subtracting(deleted)
            return Difference(next: next, removed: result.vanished.union(deleted))
        }

        guard let before = known.uids else { return nil }
        let selection = try await work.reopen(path)
        guard selection.uidValidity == known.validity else { return nil }
        let present = try await uids(.undeleted, selection, work)
        next.uids = present
        next.pending = present.subtracting(before)

        if let modSeq = known.modSeq {
            guard features.condStore, let checkpoint = selection.modSeq else { return nil }
            next.modSeq = checkpoint
            if checkpoint != modSeq, selection.messages > 0 {
                next.pending.formUnion(IndexSet(try await work.session.flags(changedSince: modSeq).keys).intersection(present))
            }
        } else {
            try await readFlags(into: &next, selection, work)
            for (old, new) in [(known.unseen, next.unseen), (known.flagged, next.flagged), (known.answered, next.answered)] {
                next.pending.formUnion((old ?? IndexSet()).symmetricDifference(new ?? IndexSet()).intersection(present))
            }
        }
        return Difference(next: next, removed: before.subtracting(present))
    }

    private func batch(_ difference: Difference, limit: Int, _ work: ImapWork) async throws -> ChangeBatch {
        var next = difference.next
        let now = next.pending.highest(limit)
        next.pending.subtract(now)
        let headers = try await headers(now, in: next.folder, validity: next.validity, work)
        // Announced but already gone
        let removed = difference.removed.union(now.subtracting(IndexSet(headers.keys)))
        return ChangeBatch(
            upserts: now.reversed().compactMap { headers[$0] },
            removals: removed.map { ImapMessageKey(folder: next.folder, validity: next.validity, uid: $0).id },
            nextCursor: next.syncCursor, hasMore: !next.pending.isEmpty)
    }
}
