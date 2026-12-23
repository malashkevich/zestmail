import ZestCore
import Foundation

/// The Gmail cursor: `gmail-history:<version>:<historyId>`.
///
/// It holds only historyId, even when the history has not been read to the end: records come in increasing id
/// order and startHistoryId returns records strictly after it, so the id of the last PROCESSED record is the
/// exact place to continue from. pageToken is not put into the cursor: its lifetime is undocumented, while the
/// cursor survives an app restart.
enum GmailCursor {
    private static let prefix = "gmail-history:1:"

    static func encode(_ historyID: UInt64) -> SyncCursor {
        SyncCursor(rawValue: Data((prefix + String(historyID)).utf8))
    }

    /// nil means the cursor is corrupted or was written by another version of the format.
    static func decode(_ cursor: SyncCursor) -> UInt64? {
        guard let text = String(data: cursor.rawValue, encoding: .utf8), text.hasPrefix(prefix) else { return nil }
        return UInt64(text.dropFirst(prefix.count))
    }
}

extension GmailBackend {
    /// Never return more messages per call, even if asked: 250 headers are 5000 quota units, the whole
    /// background budget of a minute. The rest comes with the next call, per `hasMore`.
    static let maxChangesPerBatch = 250

    /// `limit` is the number of affected messages in a batch. A history record is not split, so a single record
    /// that touches more messages than `limit` is returned whole.
    public func changes(in scope: SyncScope, since cursor: SyncCursor?, limit: Int) async throws -> ChangeBatch {
        guard scope == .account else {
            throw Self.unsupported("Gmail syncs the whole account; per-mailbox changes are not available")
        }
        guard let cursor else {
            let id = try await currentHistoryID()
            state.withLock { $0.lastSyncedHistoryID = id }
            GmailLog.event("changes: new cursor \(id)")
            return ChangeBatch(nextCursor: GmailCursor.encode(id))
        }
        // An unreadable cursor is equivalent to a stale one: the engine will rebuild the scope and get a new
        // one
        guard let start = GmailCursor.decode(cursor) else {
            GmailLog.failure("changes: unreadable cursor, full resync")
            return ChangeBatch(nextCursor: cursor, resetRequired: true)
        }

        let limit = min(max(limit, 1), Self.maxChangesPerBatch)
        var changes = HistoryChanges()
        var processed = start
        var snapshot: UInt64?
        var pageToken: String?
        var hasMore = false

        reading: repeat {
            var query = [("startHistoryId", String(start)), ("maxResults", "500")]
            query += ["messageAdded", "messageDeleted", "labelAdded", "labelRemoved"].map { ("historyTypes", $0) }
            if let pageToken { query.append(("pageToken", pageToken)) }

            let list: GmailHistoryList
            do {
                list = try await get("history", query: query, cost: GmailCost.historyList)
            } catch BackendError.notFound {
                GmailLog.event("changes: cursor \(start) expired, full resync")
                return ChangeBatch(nextCursor: cursor, resetRequired: true)
            }
            if snapshot == nil { snapshot = list.historyId.flatMap { UInt64($0) } }

            for record in list.history ?? [] {
                guard let id = UInt64(record.id) else {
                    throw BackendError.server(status: 200, message: "Unexpected history record from Gmail")
                }
                guard changes.add(record, limit: limit) else {
                    hasMore = true
                    break reading
                }
                processed = max(processed, id)
            }
            pageToken = list.nextPageToken
            if pageToken != nil, changes.count >= limit {
                hasMore = true
                break reading
            }
        } while pageToken != nil

        // The history is read to the end: the cursor is "now" as of the FIRST page. Whatever happened while we
        // were paging comes with the next call; a possible repeat is harmless, a gap is not.
        let next = hasMore ? processed : max(processed, snapshot ?? processed)

        let alive = changes.alive
        let headers = try await headers(for: alive)
        var removals = changes.deleted
        for (id, header) in zip(alive, headers) where header == nil { removals.append(id) }

        state.withLock { $0.lastSyncedHistoryID = next }
        GmailLog.event("changes: \(start) → \(next), \(alive.count) updated, \(removals.count) removed\(hasMore ? ", more to come" : "")")
        return ChangeBatch(upserts: headers.compactMap { $0 }, removals: removals.map { RemoteMessageID($0) },
                           nextCursor: GmailCursor.encode(next), hasMore: hasMore)
    }

    func currentHistoryID(maxRetries: Int = GmailBackend.maxRetries) async throws -> UInt64 {
        let profile: GmailProfile = try await get("profile", cost: GmailCost.profile, maxRetries: maxRetries)
        guard let id = profile.historyId.flatMap({ UInt64($0) }) else {
            throw BackendError.server(status: 200, message: "Gmail profile has no historyId")
        }
        return id
    }

    // MARK: - Polling

    /// The upper limit of the pause between polls on errors.
    static let maxPollBackoff: TimeInterval = 120

    /// Polls users.getProfile: 1 quota unit, the cheapest way to learn the current historyId. The first poll is
    /// immediate. Counts from the last issued cursor if there is one: a message that arrived between `changes`
    /// and the start of reading the stream is not lost.
    public func events() -> AsyncStream<BackendEvent> {
        // Several unread "something changed" signals equal one
        let (stream, continuation) = AsyncStream.makeStream(of: BackendEvent.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            await self.poll { continuation.yield(.changed(.account)) }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private func poll(_ changed: @Sendable () -> Void) async {
        var last = state.withLock { $0.lastSyncedHistoryID }
        var failures = 0
        GmailLog.event("polling started, every \(Int(pollInterval)) s")
        defer { GmailLog.event("polling stopped") }
        while !Task.isCancelled {
            var delay = pollInterval
            do {
                // Without internal retries: this loop controls the pauses on errors
                let current = try await currentHistoryID(maxRetries: 0)
                failures = 0
                if let previous = last, current > previous {
                    GmailLog.event("poll: history \(previous) → \(current), mailbox changed")
                    changed()
                }
                last = max(last ?? current, current)
            } catch {
                if Task.isCancelled { return }
                failures += 1
                delay = max(pollInterval, min(pollInterval * pow(2, Double(min(failures, 10))), Self.maxPollBackoff))
                if case BackendError.rateLimited(let retryAfter?) = error { delay = max(delay, retryAfter) }
                GmailLog.event("poll failed \(failures) in a row, next in \(Int(delay)) s")
            }
            do { try await sleep(delay) } catch { return }
        }
    }
}

/// Messages touched by history records: each once, in order of first appearance.
private struct HistoryChanges {
    private var order: [String] = []
    private var isDeleted: [String: Bool] = [:]

    var count: Int { order.count }
    var alive: [String] { order.filter { isDeleted[$0] == false } }
    var deleted: [String] { order.filter { isDeleted[$0] == true } }

    /// false means the record does not fit into `limit` and was not counted. The first record always fits,
    /// otherwise the cursor would not move.
    mutating func add(_ record: GmailHistoryList.Record, limit: Int) -> Bool {
        let added = (record.messagesAdded ?? []).map(\.message.id)
        let relabeled = ((record.labelsAdded ?? []) + (record.labelsRemoved ?? [])).map(\.message.id)
        let removed = (record.messagesDeleted ?? []).map(\.message.id)

        let new = Set(added + relabeled + removed).subtracting(order)
        guard order.isEmpty || order.count + new.count <= limit else { return false }

        for id in added + relabeled where isDeleted[id] == nil {
            order.append(id)
            isDeleted[id] = false
        }
        // Gmail does not reuse message ids, so a deletion is final
        for id in removed {
            if isDeleted[id] == nil { order.append(id) }
            isDeleted[id] = true
        }
        return true
    }
}
