import AppKit
import Observation

/// What macOS lets the app show.
enum NotificationPermission: Equatable, Sendable {
    /// macOS has not asked the user yet.
    case notAsked
    case denied
    /// Allowed, but with neither banners nor alerts: a notification goes straight to Notification Center.
    case quiet
    case allowed
}

/// The permission to notify, as macOS has it.
@MainActor
protocol NotificationAccessService: AnyObject {
    func permission() async -> NotificationPermission
    /// macOS asks the user, once. Throws when it will not ask.
    func ask() async throws
    /// Shows a notification now, even while the app is in front.
    func sendTest() async throws
}

/// For the demo: nothing is asked of the user and nothing is shown.
@MainActor
final class FakeNotificationAccess: NotificationAccessService {
    var state = NotificationPermission.allowed
    var failure: (any Error)?
    private(set) var tests = 0

    func permission() async -> NotificationPermission { state }
    func ask() async throws {
        if let failure { throw failure }
        state = .allowed
    }
    func sendTest() async throws {
        if let failure { throw failure }
        tests += 1
    }
}

/// The state behind the row in the settings. macOS keeps it and does not tell about changes, so it is asked again when the
/// user comes back to the app.
@Observable @MainActor
final class NotificationAccess {
    /// nil until macOS has answered.
    private(set) var permission: NotificationPermission?
    private(set) var isBusy = false
    /// A test notification has been handed to macOS since the settings were opened.
    private(set) var isTestSent = false
    private(set) var error: String?
    let service: any NotificationAccessService

    init(service: any NotificationAccessService) { self.service = service }

    func refresh() async {
        permission = await service.permission()
        if permission != .allowed, permission != .quiet { isTestSent = false }
    }

    func ask() async {
        await run { try await self.service.ask() }
    }

    func sendTest() async {
        isTestSent = false
        await run {
            try await self.service.sendTest()
            self.isTestSent = true
        }
    }

    private func run(_ work: () async throws -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        do { try await work() } catch { self.error = ErrorText.describe(error) }
        isBusy = false
        await refresh()
    }

    /// The page of the app in System Settings → Notifications.
    static func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Nothing can be shown at all: nil unless that is so.
    var blocked: NotificationPermission? { permission == .denied || permission == .notAsked ? permission : nil }

    // MARK: What the row says

    var isProblem: Bool { error != nil || blocked != nil }

    var title: String {
        switch permission {
        case .notAsked: "macOS hasn’t asked you about notifications yet"
        case .denied: "Notifications are turned off for \(Brand.name)"
        case .quiet: "Banners are turned off for \(Brand.name)"
        case .allowed, nil: "Banners and sound"
        }
    }

    var detail: String {
        if let error { return "macOS refused. \(error)" }
        switch permission {
        case .notAsked: return "Until you allow them, nothing is shown about new mail."
        case .denied: return "Turn on Allow Notifications for \(Brand.name) in System Settings."
        case .quiet: return "New mail only goes to Notification Center."
        case .allowed, nil:
            return isTestSent ? "Test sent. Nothing appeared? Check Focus." : "Their look is set in System Settings."
        }
    }
}
