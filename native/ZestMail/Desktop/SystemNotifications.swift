import AppKit
import UserNotifications
import ZestDesktop

/// What the user did with a notification: clicked it (`action == nil`) or pressed one of its buttons.
struct NotificationResponse {
    var target: NotificationTarget
    var action: NotificationAction?
}

/// Notifications of macOS. Create it before the app finishes launching: a click on a notification can be what
/// launched the app.
@MainActor
final class SystemNotifications: NSObject, NotificationCenterClient {
    private static let messageCategory = "message"
    private let center = UNUserNotificationCenter.current()
    var onResponse: (NotificationResponse) -> Void = { _ in }

    override init() {
        super.init()
        center.delegate = self
        let actions = NotificationAction.allCases.map {
            UNNotificationAction(identifier: $0.rawValue, title: $0.title, options: $0.opensApp ? [.foreground] : [])
        }
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.messageCategory, actions: actions, intentIdentifiers: []),
        ])
    }

    func requestPermission() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
    }

    func post(_ notification: MailNotification) async {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.subtitle = notification.subtitle
        content.body = notification.body
        content.threadIdentifier = notification.group
        content.sound = .default
        if notification.hasActions { content.categoryIdentifier = Self.messageCategory }
        // An error means the user has turned notifications off.
        try? await center.add(UNNotificationRequest(identifier: notification.target.identifier, content: content, trigger: nil))
    }

    func delivered() async -> [String] {
        await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { continuation.resume(returning: $0.map(\.request.identifier)) }
        }
    }

    func remove(_ identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func removeAll() {
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    private func respond(to identifier: String, action: String) {
        guard let target = NotificationTarget(identifier: identifier) else { return }
        if action == UNNotificationDefaultActionIdentifier {
            onResponse(NotificationResponse(target: target, action: nil))
        } else if let action = NotificationAction(rawValue: action) {
            onResponse(NotificationResponse(target: target, action: action))
        }
    }
}

extension SystemNotifications: UNUserNotificationCenterDelegate {
    /// While the user is in the app, the message is already in front of them: no banner and no sound, only a line in
    /// Notification Center, which goes away once the message is read. Without the delegate method nothing would show.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await NSApplication.shared.isActive ? [.list] : [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier, action = response.actionIdentifier
        await respond(to: identifier, action: action)
    }
}
