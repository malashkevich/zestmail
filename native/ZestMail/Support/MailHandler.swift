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
    /// Opens the place where the user chooses the app by hand: the General tab of the settings of Mail.
    func openChooser()
}

/// macOS does not let the app change which app opens the links: the App Sandbox forbids it. The user chooses by hand.
struct MailHandlerForbidden: Error {}

@MainActor
final class SystemMailHandler: MailHandlerService {
    private var app: URL? { URL(string: "mailto:").flatMap(NSWorkspace.shared.urlForApplication(toOpen:)) }

    // By the identifier: there may be several copies of the app on the disk.
    var isThisApp: Bool { app.flatMap(Bundle.init(url:))?.bundleIdentifier == Bundle.main.bundleIdentifier }
    var appName: String? { app.map { FileManager.default.displayName(atPath: $0.path(percentEncoded: false)) } }

    func makeDefault() async throws {
        do {
            try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "mailto")
        } catch {
            // Launch Services says "permission denied" with the old code of a file that cannot be opened, and AppKit words it so.
            throw Self.isForbidden(error) ? MailHandlerForbidden() : error
        }
    }

    private static let permissionDenied = -54

    private static func isForbidden(_ error: any Error) -> Bool {
        var next: NSError? = error as NSError
        while let error = next {
            if error.domain == NSOSStatusErrorDomain, error.code == permissionDenied { return true }
            // The same refusal as AppKit hands it over, should it come without the code under it.
            if error.domain == NSCocoaErrorDomain, error.code == NSFileReadUnknownError { return true }
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Mail's own link to the General tab of its settings, where "Default email reader" is. Apple does not document it.
    private static let mailGeneralSettings = URL(string: "mail-pref-pane://generalpref")

    func openChooser() {
        if let link = Self.mailGeneralSettings, NSWorkspace.shared.open(link) { return }
        // Without the link the user at least gets Mail in front, and the row says where to go from there.
        guard let mail = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") else { return }
        NSWorkspace.shared.openApplication(at: mail, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// For the demo: the settings of macOS stay as they are.
@MainActor
final class FakeMailHandler: MailHandlerService {
    var isThisApp = false
    var failure: (any Error)?
    private(set) var chooserOpenings = 0
    var appName: String? { isThisApp ? Brand.name : "Mail" }
    func makeDefault() async throws {
        if let failure { throw failure }
        isThisApp = true
    }
    func openChooser() { chooserOpenings += 1 }
}

/// The state behind the button in the settings. macOS keeps it and does not tell about changes, so it is asked again when
/// the user comes back to the app.
@Observable @MainActor
final class MailHandler {
    private(set) var isThisApp: Bool
    private(set) var appName: String?
    private(set) var isChanging = false
    private(set) var error: String?
    /// macOS has refused to let the app change it: the user is shown where to choose it.
    private(set) var isChosenByHand = false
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

    func openChooser() { service.openChooser() }

    func makeDefault() async {
        guard !isChanging else { return }
        isChanging = true
        error = nil
        do { try await service.makeDefault() } catch is MailHandlerForbidden {
            isChosenByHand = true
            service.openChooser()
        } catch { self.error = ErrorText.describe(error) }
        isChanging = false
        let problem = error
        refresh()
        // Saying no in the system's question is an error too, but not one to report as a failure of the app.
        if isThisApp { error = nil } else { error = problem }
    }
}
