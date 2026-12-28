import AppKit
import UserNotifications
import ZestDesktop

/// What the user did with a notification: clicked it (`action == nil`) or pressed one of its buttons.
struct NotificationResponse {
    var target: NotificationTarget
    var action: NotificationAction?
    /// The video call of the event, see `MailNotification.url`.
    var url: URL?
}

/// Notifications of macOS. Create it before the app finishes launching: a click on a notification can be what
/// launched the app.
@MainActor
final class SystemNotifications: NSObject, NotificationCenterClient {
    private static let messageCategory = "message", callCategory = "call"
    private nonisolated static let urlKey = "url"
    private nonisolated static let testIdentifier = "test"
    private let center = UNUserNotificationCenter.current()
    var onResponse: (NotificationResponse) -> Void = { _ in }

    override init() {
        super.init()
        center.delegate = self
        let categories = [(Self.messageCategory, NotificationAction.forMessages), (Self.callCategory, NotificationAction.forCalls)]
        center.setNotificationCategories(Set(categories.map { name, actions in
            UNNotificationCategory(identifier: name, actions: actions.map {
                UNNotificationAction(identifier: $0.rawValue, title: $0.title, options: $0.opensApp ? [.foreground] : [])
            }, intentIdentifiers: [])
        }))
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
        if notification.hasActions {
            content.categoryIdentifier = notification.actions == NotificationAction.forCalls ? Self.callCategory : Self.messageCategory
        }
        if let url = notification.url { content.userInfo = [Self.urlKey: url.absoluteString] }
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

    private func respond(to identifier: String, action: String, url: URL?) {
        guard let target = NotificationTarget(identifier: identifier) else { return }
        if action == UNNotificationDefaultActionIdentifier {
            onResponse(NotificationResponse(target: target, action: nil, url: url))
        } else if let action = NotificationAction(rawValue: action) {
            onResponse(NotificationResponse(target: target, action: action, url: url))
        }
    }
}

extension SystemNotifications: NotificationAccessService {
    func permission() async -> NotificationPermission {
        await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                continuation.resume(returning: Self.permission(settings.authorizationStatus, alert: settings.alertSetting, style: settings.alertStyle))
            }
        }
    }

    private nonisolated static func permission(_ status: UNAuthorizationStatus, alert: UNNotificationSetting,
                                               style: UNAlertStyle) -> NotificationPermission {
        switch status {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: alert == .enabled && style != .none ? .allowed : .quiet
        }
    }

    func ask() async throws {
        _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
    }

    func sendTest() async throws {
        let content = UNMutableNotificationContent()
        content.title = "Notifications work"
        content.body = "This is how \(Brand.name) tells you about new mail."
        content.sound = .default
        center.removeDeliveredNotifications(withIdentifiers: [Self.testIdentifier])
        try await center.add(UNNotificationRequest(identifier: Self.testIdentifier, content: content, trigger: nil))
    }
}

extension SystemNotifications: UNUserNotificationCenterDelegate {
    /// While the user is in the app, the message is already in front of them: no banner and no sound, only a line in
    /// Notification Center, which goes away once the message is read. An event is not: its reminder always comes in full.
    /// Without the delegate method nothing would show.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        if case .event? = NotificationTarget(identifier: notification.request.identifier) { return [.banner, .list, .sound] }
        // The user has just asked to see one.
        if notification.request.identifier == Self.testIdentifier { return [.banner, .list, .sound] }
        return await NSApplication.shared.isActive ? [.list] : [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier, action = response.actionIdentifier
        let url = (response.notification.request.content.userInfo[Self.urlKey] as? String).flatMap(URL.init(string:))
        await respond(to: identifier, action: action, url: url)
    }
}
