import ZestDesktop

/// With several mailboxes a notification says which one it is for. The address comes first in the text: a long
/// preview would push it out of the banner, and the title is the sender's.
@MainActor
final class LabelledNotifications: NotificationCenterClient {
    private let base: any NotificationCenterClient
    /// nil: there is only one mailbox, nothing to tell apart.
    private let label: () -> String?

    init(_ base: any NotificationCenterClient, label: @escaping () -> String?) {
        self.base = base
        self.label = label
    }

    func requestPermission() async { await base.requestPermission() }

    func post(_ notification: MailNotification) async {
        var notification = notification
        if let label = label() {
            notification.body = notification.body.isEmpty ? label : "\(label)\n\(notification.body)"
        }
        await base.post(notification)
    }

    func delivered() async -> [String] { await base.delivered() }
    func remove(_ identifiers: [String]) { base.remove(identifiers) }
    func removeAll() { base.removeAll() }
}
