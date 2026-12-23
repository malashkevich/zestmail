import Foundation
import ZestCore

/// The "All Mail" container: one request to it is enough instead of going through the folders. The fallback is
/// the name under which Gmail returns it without a role mark.
public func allMailMailbox(in mailboxes: [RemoteMailbox]) -> RemoteMailbox? {
    mailboxes.first { $0.role == .all || ["[gmail]/all mail", "[google mail]/all mail"].contains($0.name.lowercased()) }
}

/// Where to search: the current container, Inbox, Sent, Archive, then the rest. Without Junk and Trash.
/// Searching only the current container is allowed in any of them, including Trash.
public func searchMailboxes(_ mailboxes: [RemoteMailbox], current: RemoteMailboxID, wholeAccount: Bool) -> [RemoteMailboxID] {
    guard wholeAccount, !mailboxes.isEmpty else { return [current] }
    func priority(_ mailbox: RemoteMailbox) -> Int {
        if mailbox.id == current { return 0 }
        return switch mailbox.role {
        case .inbox: 1
        case .sent: 2
        case .archive: 3
        default: 4
        }
    }
    var seen = Set<RemoteMailboxID>()
    return mailboxes.filter { $0.role != .junk && $0.role != .trash }
        .stableSorted { priority($0) < priority($1) }
        .map(\.id)
        .filter { seen.insert($0).inserted }
}

/// Adds a new page to the messages already shown. A repeat updates the message in its place; a new folder
/// version drops all previous messages of that folder.
public func mergeMessages(_ previous: [SearchableMessage], with incoming: [SearchableMessage]) -> [SearchableMessage] {
    let versions = MailboxVersions(incoming)
    var rows: [SearchableMessage] = []
    var positions: [RemoteMessageID: Int] = [:]
    func put(_ message: SearchableMessage) {
        if let position = positions[message.id] {
            rows[position] = message
        } else {
            positions[message.id] = rows.count
            rows.append(message)
        }
    }
    for message in previous where !versions.isStale(message) { put(message) }
    incoming.forEach(put)
    return rows
}

public struct SearchPageRequest: Sendable, Hashable {
    public var mailbox: RemoteMailboxID
    public var before: PageToken?
    public init(mailbox: RemoteMailboxID, before: PageToken? = nil) { self.mailbox = mailbox; self.before = before }
}

/// Loads pages, at most two at a time: connections are also needed for reading messages. Each folder has its
/// own cursor. A failure of one folder comes as nil and does not affect the others. After the task is cancelled
/// `onPage` is not called any more.
public func fetchSearchPages<Page: Sendable>(
    _ requests: [SearchPageRequest],
    isolation: isolated (any Actor)? = #isolation,
    fetch: @escaping @Sendable (SearchPageRequest) async throws -> Page,
    onPage: (SearchPageRequest, Page?) -> Void
) async {
    await withTaskGroup(of: (SearchPageRequest, Page?).self) { group in
        var queue = requests.makeIterator()
        func startNext() {
            guard !Task.isCancelled, let request = queue.next() else { return }
            group.addTask { (request, try? await fetch(request)) }
        }
        startNext()
        startNext()
        while let (request, page) = await group.next() {
            if !Task.isCancelled { onPage(request, page) }
            startNext()
        }
    }
}
