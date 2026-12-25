import ZestCore
import ZestStore
import Foundation
import Observation

/// A sidebar row: a system container or a node of the custom tree.
struct MailboxNode: Identifiable, Hashable {
    var id: MailboxID
    var title: String
    var role: MailboxRole?
    var kind: ContainerKind
    var unreadCount: Int
    /// nil means a leaf (OutlineGroup draws no triangle).
    var children: [MailboxNode]?
    /// Instead of the usual icon.
    var symbol: String?

    var systemImage: String {
        if let symbol { return symbol }
        return switch role {
        case .inbox: "tray"
        case .flagged: "flag"
        case .drafts: "doc"
        case .sent: "paperplane"
        case .archive: "archivebox"
        case .all: "tray.full"
        case .junk: "xmark.bin"
        case .trash: "trash"
        case nil: kind == .labels ? "tag" : "folder"
        }
    }
}

/// The account's containers from the database. The list and counters are updated by observation; it never goes
/// to the network itself.
@Observable @MainActor
final class SidebarModel {
    enum State: Equatable {
        /// The database has no containers yet (the very first launch).
        case loading
        case loaded
        /// The database could not be read.
        case failed(String)
    }

    /// The order of system containers in the sidebar.
    static let roleOrder: [MailboxRole] = [.inbox, .flagged, .drafts, .sent, .archive, .all, .junk, .trash]

    private(set) var state: State = .loading
    private(set) var roleNodes: [MailboxNode] = []
    private(set) var userNodes: [MailboxNode] = []
    /// Snoozed conversations: the app's own label or folder. nil until something is snoozed for the first time.
    private(set) var snoozedNode: MailboxNode?
    var snoozedID: MailboxID? { snoozedNode?.id }
    /// Expanded nodes of the custom container tree.
    var expanded: Set<MailboxID> = []
    private var index: [MailboxID: MailboxNode] = [:]
    @ObservationIgnored var onChange: () -> Void = {}

    private let store: Store
    private let account: AccountID
    private var task: Task<Void, Never>?

    init(store: Store, account: AccountID) {
        self.store = store
        self.account = account
    }

    var defaultMailboxID: MailboxID? {
        roleNodes.first { $0.role == .inbox }?.id ?? roleNodes.first?.id ?? userNodes.first?.id
    }

    func node(for id: MailboxID) -> MailboxNode? { index[id] }

    /// Show containers from the database and watch them. A repeated call does nothing.
    func start() {
        guard task == nil else { return }
        let query = store.mailboxes(of: account)
        // The first read is immediate so that the list is there in the first frame.
        if let mailboxes = try? query.fetchNow() { apply(mailboxes) }
        task = Task { [weak self] in
            do {
                for try await mailboxes in query.values {
                    guard let self, !Task.isCancelled else { return }
                    self.apply(mailboxes)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                // Don't hide a list that is already shown.
                if self.index.isEmpty { self.state = .failed(ErrorText.describe(error)) }
                self.task = nil
            }
        }
    }

    /// What has just been written, without waiting for the observation.
    func reload() {
        if let mailboxes = try? store.mailboxes(of: account).fetchNow() { apply(mailboxes) }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    private func apply(_ mailboxes: [MailboxItem]) {
        // System ones: one per role, in a fixed order.
        var byRole: [MailboxRole: MailboxItem] = [:]
        for mailbox in mailboxes {
            if let role = mailbox.role, byRole[role] == nil { byRole[role] = mailbox }
        }
        roleNodes = Self.roleOrder.compactMap { role in
            byRole[role].map { Self.node($0, title: Self.title(for: role), children: nil) }
        }

        // Custom ones: a tree by parentID, alphabetically. Orphans go to the root.
        let own = AppMailbox.hidden(in: mailboxes)
        let user = mailboxes.filter { $0.role == nil && !own.contains($0.id) }
        snoozedNode = AppMailbox.snoozed(in: mailboxes).map {
            var node = Self.node($0, title: "Snoozed", children: nil)
            node.symbol = "clock"
            return node
        }
        let ids = Set(user.map(\.id))
        let grouped = Dictionary(grouping: user) { mailbox in
            mailbox.parentID.flatMap { ids.contains($0) ? $0 : nil }
        }
        func build(parent: MailboxID?, depth: Int) -> [MailboxNode] {
            (grouped[parent] ?? [])
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { mailbox in
                    let children = depth < 32 ? build(parent: mailbox.id, depth: depth + 1) : []
                    return Self.node(mailbox, title: mailbox.name, children: children.isEmpty ? nil : children)
                }
        }
        userNodes = build(parent: nil, depth: 0)

        var index: [MailboxID: MailboxNode] = [:]
        func register(_ nodes: [MailboxNode]) {
            for node in nodes {
                index[node.id] = node
                register(node.children ?? [])
            }
        }
        register(roleNodes)
        register(snoozedNode.map { [$0] } ?? [])
        register(userNodes)
        self.index = index
        state = mailboxes.isEmpty ? .loading : .loaded
        onChange()
    }

    private static func node(_ mailbox: MailboxItem, title: String, children: [MailboxNode]?) -> MailboxNode {
        MailboxNode(id: mailbox.id, title: title, role: mailbox.role, kind: mailbox.kind,
                    unreadCount: mailbox.unreadCount, children: children)
    }

    /// The names of system containers are the same for all backends.
    static func title(for role: MailboxRole) -> String {
        switch role {
        case .inbox: "Inbox"
        case .flagged: "Flagged"
        case .drafts: "Drafts"
        case .sent: "Sent"
        case .archive: "Archive"
        case .all: "All Mail"
        case .junk: "Junk"
        case .trash: "Trash"
        }
    }
}
