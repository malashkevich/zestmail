import AppKit
import Observation

/// Which app opens `mailto:` links.
@MainActor
protocol MailHandlerService: AnyObject {
    var isThisApp: Bool { get }
    /// The name of the current one; nil if there is none.
    var appName: String? { get }
    /// macOS asks the user itself, and may refuse.
    func makeDefault() async throws
}

@MainActor
final class SystemMailHandler: MailHandlerService {
    private var app: URL? { URL(string: "mailto:").flatMap(NSWorkspace.shared.urlForApplication(toOpen:)) }

    // By the identifier: there may be several copies of the app on the disk.
    var isThisApp: Bool { app.flatMap(Bundle.init(url:))?.bundleIdentifier == Bundle.main.bundleIdentifier }
    var appName: String? { app.map { FileManager.default.displayName(atPath: $0.path(percentEncoded: false)) } }

    func makeDefault() async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "mailto")
    }
}

/// For the demo: the settings of macOS stay as they are.
@MainActor
final class FakeMailHandler: MailHandlerService {
    var isThisApp = false
    var failure: (any Error)?
    var appName: String? { isThisApp ? Brand.name : "Mail" }
    func makeDefault() async throws {
        if let failure { throw failure }
        isThisApp = true
    }
}

/// The state behind the button in the settings. macOS keeps it and does not tell about changes, so it is asked again when
/// the user comes back to the app.
@Observable @MainActor
final class MailHandler {
    private(set) var isThisApp: Bool
    private(set) var appName: String?
    private(set) var isChanging = false
    private(set) var error: String?
    let service: any MailHandlerService

    init(service: any MailHandlerService) {
        self.service = service
        isThisApp = service.isThisApp
        appName = service.appName
    }

    func refresh() {
        isThisApp = service.isThisApp
        appName = service.appName
        if isThisApp { error = nil }
    }

    func makeDefault() async {
        guard !isChanging else { return }
        isChanging = true
        error = nil
        do { try await service.makeDefault() } catch { self.error = ErrorText.describe(error) }
        isChanging = false
        let problem = error
        refresh()
        // Saying no in the system's question is an error too, but not one to report as a failure of the app.
        if isThisApp { error = nil } else { error = problem }
    }
}
