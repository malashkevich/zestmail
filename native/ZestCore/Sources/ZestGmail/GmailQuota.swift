import Foundation
import Synchronization

/// Method prices in quota units: https://developers.google.com/workspace/gmail/api/reference/quota (checked
/// against the documentation in December 2026).
enum GmailCost {
    static let profile = 1
    static let labels = 1
    static let labelChange = 5
    static let historyList = 2
    static let messagesList = 5
    static let messageMetadata = 20
    static let messageRaw = 60
    static let thread = 40
    static let modify = 5
    static let batchModify = 50
    static let trash = 20
    static let send = 100
    static let draftsList = 5
    static let draftCreate = 10
    static let draftUpdate = 15
    static let draftDelete = 10
    static let settings = 1
    static let settingsChange = 5
}

/// Keeps us within the Gmail quota: 6000 units per minute per user. A message with format=metadata costs 20, so
/// more than 300 headers per minute are impossible; without the limiter the very first large load would run
/// into a 403 for a whole minute.
///
/// A sliding window: a request gets the nearest time when it fits into the limit. Background requests (headers)
/// don't use the reserve left for user actions, so opening a message or marking it read does not wait for a
/// load to finish. Bodies downloaded in advance leave a part to the other background requests too: otherwise the
/// headers of new mail would wait for them for up to a minute.
final class QuotaLimiter: Sendable {
    static let window: TimeInterval = 60
    static let limit = 6000
    static let backgroundLimit = 5000
    /// 50 bodies a minute.
    static let aheadLimit = 3000

    private struct Entry { var time: TimeInterval; var cost: Int }
    private let entries = Mutex<[Entry]>([])
    private let now: @Sendable () -> TimeInterval

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

    /// Reserves a slot and returns how many seconds to wait before the request.
    func reserve(cost: Int, interactive: Bool, isAhead: Bool = false) -> TimeInterval {
        let current = now()
        let limit = interactive ? Self.limit : isAhead ? Self.aheadLimit : Self.backgroundLimit
        return entries.withLock { entries in
            entries.removeAll { $0.time <= current - Self.window }
            func fits(at time: TimeInterval) -> Bool {
                entries.reduce(0) { $0 + ($1.time > time - Self.window && $1.time <= time ? $1.cost : 0) } + cost <= limit
            }
            // Room is freed only when some request drops out of the window
            var time = current
            if !fits(at: time) {
                let candidates = entries.map { $0.time + Self.window }.sorted()
                time = candidates.first(where: fits) ?? candidates.last ?? current
            }
            entries.append(Entry(time: time, cost: cost))
            return time - current
        }
    }
}
