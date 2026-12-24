import Foundation
import ZestCore
import ZestStore

/// The system's notifications. The app implements it with UserNotifications; the demo mailbox and tests use
/// `FakeNotificationCenter`.
@MainActor
public protocol NotificationCenterClient: AnyObject {
    /// Asks the user once; afterwards does nothing.
    func requestPermission() async
    /// Shows the notification. One with the same identifier is replaced.
    func post(_ notification: MailNotification) async
    /// Identifiers of the notifications still in Notification Center.
    func delivered() async -> [String]
    func remove(_ identifiers: [String])
    func removeAll()
}

/// Turns new mail into notifications and takes them back once the message has been read or has left Inbox, here
/// or on another device.
@MainActor
public final class MailNotifier {
    private let store: Store
    private let account: AccountID
    private let center: any NotificationCenterClient
    /// Which of the new messages to tell about, by the user's settings. Everything by default.
    public var select: @MainActor ([MessageRow]) async -> [MessageRow] = { $0 }
    private var tasks: [Task<Void, Never>] = []

    public init(store: Store, account: AccountID, center: any NotificationCenterClient) {
        self.store = store
        self.account = account
        self.center = center
    }

    /// - Parameter newMail: `SyncEngine.newMail()`, subscribed before the engine starts.
    public func start(newMail: AsyncStream<[MessageID]>) {
        guard tasks.isEmpty else { return }
        let unread = store.unreadInInbox(of: account)
        tasks = [
            Task { [weak self, center] in
                await center.requestPermission()
                for await ids in newMail {
                    guard let self, !Task.isCancelled else { return }
                    await self.announce(ids)
                }
            },
            Task { [weak self] in
                do {
                    for try await ids in unread.values {
                        guard let self, !Task.isCancelled else { return }
                        await self.withdraw(keeping: ids)
                    }
                } catch {}
            },
        ]
    }

    /// Stops the work. What has been shown stays: it can still be clicked after the next launch.
    public func stop() {
        for task in tasks { task.cancel() }
        tasks = []
    }

    /// The user is looking at the app: the summary has done its job.
    public func removeSummary() {
        center.remove([NotificationTarget.inbox(account).identifier])
    }

    /// The conversation is back at the top of the inbox.
    public func announceReturned(_ id: MessageID, isNoReply: Bool) async {
        guard let row = try? await store.rows([id]).fetch().first else { return }
        await center.post(.returned(row, isNoReply: isNoReply, account: account))
    }

    /// The user has seen it.
    public func removeReturned(_ id: MessageID) { center.remove([NotificationTarget.returned(account, id).identifier]) }

    /// These scheduled messages wait for the user. None: takes the notification back.
    public func announceUnsent(_ subjects: [String]) async {
        if subjects.isEmpty { center.remove([NotificationTarget.unsent(account).identifier]) } else { await center.post(.unsent(subjects, account: account)) }
    }

    /// The mailbox is being disconnected: takes back all its notifications, reminders of events included. Those of other mailboxes stay. Call after
    /// `stop()`.
    public func removeAll() async {
        let own = await center.delivered().filter { NotificationTarget(identifier: $0)?.account == account }
        if !own.isEmpty { center.remove(own) }
    }

    private func announce(_ ids: [MessageID]) async {
        guard let new = try? await store.rows(ids).fetch() else { return }
        let rows = await select(new)
        guard !rows.isEmpty else { return }
        for notification in MailNotification.make(for: rows, account: account) {
            guard !Task.isCancelled else { return }
            await center.post(notification)
        }
        // A message may have been read while its notification was on the way.
        if let unread = try? await store.unreadInInbox(of: account).fetch() { await withdraw(keeping: unread) }
    }

    private func withdraw(keeping unread: Set<MessageID>) async {
        let stale = await center.delivered().filter { identifier in
            guard let target = NotificationTarget(identifier: identifier), target.account == account else { return false }
            return switch target {
            case let .message(_, id): !unread.contains(id)
            case .inbox: unread.isEmpty
            // `EventReminderNotifier` looks after these.
            case .event: false
            // It may have been read long ago. Goes away when the user opens it, see `removeReturned`.
            case .returned, .unsent: false
            }
        }
        if !stale.isEmpty, !Task.isCancelled { center.remove(stale) }
    }
}

/// Notifications in memory: the demo mailbox must not disturb the user.
@MainActor
public final class FakeNotificationCenter: NotificationCenterClient {
    /// Everything that was ever shown, in order.
    public private(set) var posted: [MailNotification] = []
    /// What is in Notification Center now.
    public private(set) var visible: [MailNotification] = []
    public private(set) var permissionRequests = 0

    public init() {}

    public func requestPermission() async { permissionRequests += 1 }
    public func post(_ notification: MailNotification) async {
        posted.append(notification)
        visible.removeAll { $0.target == notification.target }
        visible.append(notification)
    }
    public func delivered() async -> [String] { visible.map(\.target.identifier) }
    public func remove(_ identifiers: [String]) { visible.removeAll { identifiers.contains($0.target.identifier) } }
    public func removeAll() { visible = [] }
}
