import Foundation
import ZestCore
import ZestStore

/// What to search for on the server. The container is a local one.
public struct ServerSearch: Sendable, Hashable {
    /// Words separated by spaces; phrases in double quotes.
    public var text: String
    public var participant: RemoteQuery.Participant?
    /// nil means the whole account without Trash and Junk.
    public var mailbox: MailboxID?
    public init(text: String, participant: RemoteQuery.Participant? = nil, mailbox: MailboxID? = nil) {
        self.text = text; self.participant = participant; self.mailbox = mailbox
    }
}

public struct ServerSearchPage: Sendable, Equatable {
    /// A position in the server's results. Valid only for the same query.
    public struct Position: Sendable, Equatable { let token: PageToken }

    /// The found messages, already written to the database. The server searches approximately: the caller does
    /// the exact check.
    public var messages: [MessageID]
    /// How many of them the database did not know.
    public var downloaded: Int
    /// nil means the server has looked through all the mail.
    public var next: Position?
}

// Server search: messages that are not on this Mac yet.
extension SyncEngine {
    /// Searches the server and writes the found messages the database did not have. Headers are requested only
    /// for those: they cost many times more than the search itself. Old finds don't appear in container lists
    /// until scrolling reaches them.
    ///
    /// There are no automatic retries: the user's query may have changed already. Cancelling the task stops the
    /// search.
    public func search(_ query: ServerSearch, from position: ServerSearchPage.Position? = nil) async throws -> ServerSearchPage {
        var remoteMailbox: RemoteMailboxID?
        if let mailbox = query.mailbox {
            guard let remote = try await store.remoteID(of: mailbox, account: account) else { throw StoreError.mailboxNotFound }
            remoteMailbox = remote
        }
        let remote = RemoteQuery(text: query.text, participant: query.participant, mailbox: remoteMailbox)
        let found = try await call { [backend] in try await backend.search(remote, page: position?.token) }
        let unknown = try await store.unknown(found.ids, account: account).count
        let messages = try await receive(found.ids)
        return ServerSearchPage(messages: messages, downloaded: unknown, next: found.nextToken.map(ServerSearchPage.Position.init))
    }

    /// Downloads the missing messages. The protection against stale responses is the same as for list pages.
    func receive(_ ids: [RemoteMessageID]) async throws -> [MessageID] {
        pageFetches += 1
        defer {
            pageFetches -= 1
            if pageFetches == 0 { touched = [:] }
        }
        while true {
            let started = tick(), generation = rebuilds
            let missing = try await store.unknown(ids, account: account)
            guard !missing.isEmpty else { return try await store.localIDs(ids, account: account) }
            let headers = try await call { [backend] in try await backend.fetchHeaders(missing) }
            try await ensureMailboxes(for: headers)
            // Nobody watches a folder that was never opened. Without a cursor, a message from it would stay in
            // the database forever as it was found. After that the headers are needed again: changes that
            // happened before the cursor will not come.
            let isTracked = try await track(headers)
            try Task.checkCancellation()
            guard isTracked, generation == rebuilds else { continue }
            let newer = Set(touched.filter { $0.value > started }.keys)
            return try await store.applyFound(headers, ids: ids, account: account, skipping: newer)
        }
    }

    /// false means new cursors have appeared.
    private func track(_ headers: [RemoteHeader]) async throws -> Bool {
        guard capabilities.syncScope == .mailbox else { return true }
        let known = try await store.mailboxMap(of: account)
        var wasTracked = true
        for mailbox in Set(headers.flatMap(\.mailboxes)).compactMap({ known[$0] }) {
            let scope = StoredScope.mailbox(mailbox)
            guard try await store.cursor(of: scope, account: account) == nil else { continue }
            try await ensureCursor(scope)
            wasTracked = false
        }
        return wasTracked
    }
}
