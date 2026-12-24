import AppKit

/// Links that leave the app.
@MainActor
enum ExternalLinks {
    static func open(_ url: URL) {
        #if DEBUG
        // The demo's senders do not exist, and a self-check must not open a browser.
        if let intercept { return intercept(url) }
        #endif
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
        NSWorkspace.shared.open(url)
    }

    #if DEBUG
    static var intercept: ((URL) -> Void)?
    #endif
}
