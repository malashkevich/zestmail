import Foundation
import Observation

public enum LoginItemStatus: Sendable {
    case off, on
    /// Turned on here, but the user has to allow it in System Settings.
    case needsApproval
}

/// The system's list of apps opened at login. The app implements it with SMAppService.
@MainActor
public protocol LoginItemService: AnyObject {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
}

/// The "open at login" switch. The system keeps the state, there is no copy of it in the app's settings: the user
/// can also change it in System Settings.
@Observable @MainActor
public final class LoginItem {
    public private(set) var status: LoginItemStatus
    /// Why the last change did not work.
    public private(set) var error: String?
    private let service: any LoginItemService

    public init(service: any LoginItemService) {
        self.service = service
        status = service.status
    }

    public var isOn: Bool { status != .off }

    public func setOn(_ isOn: Bool) {
        error = nil
        refresh()
        guard isOn != self.isOn else { return }
        do {
            try isOn ? service.register() : service.unregister()
            refresh()
        } catch {
            refresh()
            // Registration also fails when it only lacks the user's approval, and the status says so.
            if isOn != self.isOn { self.error = error.localizedDescription }
        }
    }

    /// The state may have changed outside the app.
    public func refresh() {
        let current = service.status
        if current != status { status = current }
    }
}

/// The demo mailbox must not add itself to the user's login items.
@MainActor
public final class FakeLoginItemService: LoginItemService {
    public var status: LoginItemStatus = .off
    /// What `register()` leads to.
    public var statusAfterRegistering: LoginItemStatus = .on
    public var failure: (any Error)?

    public init() {}
    public func register() throws {
        status = statusAfterRegistering
        if let failure { throw failure }
    }
    public func unregister() throws {
        if let failure { throw failure }
        status = .off
    }
}
