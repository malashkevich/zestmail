import AppKit
import SwiftUI
import WebKit
import ZestMime

/// Shows the prepared HTML of a message. Protection: JavaScript is off, storage is not persisted to disk,
/// baseURL is empty, all network loads are blocked by content rules (images only after "Show images"), any
/// navigation is cancelled, http/https links open in the system, mailto links in our compose window. The content height is measured after
/// loading (by an app script in a separate world, message scripts are still off) and reported outside: the card
/// grows with the message.
struct MessageWebView: NSViewRepresentable {
    /// nil means the message is still being prepared: the previous page stays (the view hides it).
    let html: String?
    let allowRemoteImages: Bool
    let openMailLink: (MailtoURL) -> Void
    /// The content height and the HTML it refers to (what is really on the screen).
    var onContentHeight: (CGFloat, String) -> Void = { _, _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> EmbeddedWebView {
        let webView = WebViewPool.shared.take()
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        let coordinator = context.coordinator
        webView.onWidthChange = { [weak webView, weak coordinator] in
            guard let webView else { return }
            coordinator?.measure(webView)
        }
        return webView
    }

    func updateNSView(_ webView: EmbeddedWebView, context: Context) {
        context.coordinator.onContentHeight = onContentHeight
        context.coordinator.openMailLink = openMailLink
        if let html {
            context.coordinator.show(html: html, allowRemoteImages: allowRemoteImages, in: webView)
        }
    }

    static func dismantleNSView(_ webView: EmbeddedWebView, coordinator: Coordinator) {
        coordinator.cancel()
        WebViewPool.shared.giveBack(webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private var shown: (html: String, allowRemoteImages: Bool)?
        private var loadTask: Task<Void, Never>?
        private var pendingHTML: String?
        private var navigation: WKNavigation?
        /// Exactly one navigation is allowed: loading our HTML.
        private var expectingLoad = false
        var onContentHeight: (CGFloat, String) -> Void = { _, _ in }
        var openMailLink: (MailtoURL) -> Void = { _ in }
        /// The HTML whose loading has finished.
        private var displayedHTML: String?

        func show(html: String, allowRemoteImages: Bool, in webView: WKWebView) {
            if let shown, shown.html == html, shown.allowRemoteImages == allowRemoteImages { return }
            shown = (html, allowRemoteImages)
            loadTask?.cancel()
            loadTask = Task { [weak webView] in
                do {
                    let rules = try await ContentRules.shared.lists()
                    guard !Task.isCancelled, let webView else { return }
                    let controller = webView.configuration.userContentController
                    controller.removeAllContentRuleLists()
                    controller.add(allowRemoteImages ? rules.imagesOnly : rules.blockAll)
                    expectingLoad = true
                    displayedHTML = nil
                    pendingHTML = html
                    navigation = webView.loadHTMLString(html, baseURL: nil)
                } catch {
                    // Without the blocking rules the message is not shown: better empty than a leak.
                    NSLog("ZestMail: content rule lists failed to compile: %@", String(describing: error))
                    guard let webView else { return }
                    expectingLoad = true
                    webView.loadHTMLString(Self.rulesErrorPage, baseURL: nil)
                }
            }
        }

        func cancel() { loadTask?.cancel() }

        /// The document height. Take the height of body (the document is never smaller than the viewport,
        /// otherwise the card would never shrink), but also account for what overflows body.
        func measure(_ webView: WKWebView) {
            let script = """
                (function() {
                  var body = document.body, root = document.documentElement;
                  if (!body || !root) { return 0; }
                  var height = Math.max(body.scrollHeight, body.getBoundingClientRect().height);
                  if (root.scrollHeight > window.innerHeight + 1) { height = Math.max(height, root.scrollHeight); }
                  return Math.ceil(height);
                })()
                """
            // Until the new page has loaded there is nothing to measure: the height would be that of the
            // previous message.
            guard let html = displayedHTML else { return }
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, self.displayedHTML == html, case let .success(value) = result, let number = value as? NSNumber else { return }
                let height = CGFloat(number.doubleValue)
                if height > 0 { self.onContentHeight(height, html) }
            }
        }

        // MARK: WKNavigationDelegate

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // A reused view may still be finishing its empty page.
            guard navigation === self.navigation else { return }
            displayedHTML = pendingHTML
            measure(webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
            if expectingLoad, isMainFrame, navigationAction.navigationType == .other,
               url?.absoluteString == "about:blank" {
                expectingLoad = false
                decisionHandler(.allow)
                return
            }
            if navigationAction.navigationType == .linkActivated, let url {
                open(url)
            }
            decisionHandler(.cancel)
        }

        // MARK: WKUIDelegate

        /// Links with target="_blank": open in the system, don't create a new window.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                open(url)
            }
            return nil
        }

        private func open(_ url: URL) {
            if let link = MailtoURL(url) { openMailLink(link) } else { ExternalLinks.open(url) }
        }

        private static let rulesErrorPage = """
            <html><body style="font: 13px -apple-system; color: GrayText; padding: 24px">
            This message can’t be displayed safely right now.</body></html>
            """
    }
}

/// Spare web views. A new one starts a process of its own, which takes longer than drawing a message, and a
/// conversation needs several at once.
@MainActor
private final class WebViewPool {
    static let shared = WebViewPool()
    private static let spareCount = 5, maximum = 8
    private var spare: [EmbeddedWebView] = []

    func take() -> EmbeddedWebView {
        let webView = spare.popLast() ?? Self.make()
        // Prepare the next ones when the main thread is free.
        Task {
            guard spare.count < Self.spareCount else { return }
            try? await Task.sleep(for: .seconds(1))
            while spare.count < Self.spareCount {
                let next = Self.make()
                // The process starts with the first page.
                next.loadHTMLString("", baseURL: nil)
                spare.insert(next, at: 0)
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return webView
    }

    /// The message leaves the view before it waits for another one.
    func giveBack(_ webView: EmbeddedWebView) {
        webView.stopLoading()
        webView.onWidthChange = nil
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        guard spare.count < Self.maximum else { return }
        webView.magnification = 1
        webView.configuration.userContentController.removeAllContentRuleLists()
        webView.loadHTMLString("", baseURL: nil)
        Task {
            // SwiftUI is still taking the view out of the window.
            try? await Task.sleep(for: .milliseconds(100))
            webView.removeFromSuperview()
            spare.append(webView)
        }
    }

    private static func make() -> EmbeddedWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.suppressesIncrementalRendering = true
        let webView = EmbeddedWebView(frame: .zero, configuration: configuration)
        // A link preview (force click) would load the page, so it is off.
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = true
        webView.underPageBackgroundColor = .readerCard
        return webView
    }
}

/// WKWebView inside a scrollable card: hands vertical scrolling to the outer ScrollView and keeps horizontal
/// scrolling (wide messages) for itself; reports a width change so that the height is measured again.
final class EmbeddedWebView: WKWebView {
    var onWidthChange: (() -> Void)?
    private var measuredWidth: CGFloat = 0

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX), let outer = enclosingScrollView {
            outer.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard abs(newSize.width - measuredWidth) >= 1 else { return }
        measuredWidth = newSize.width
        onWidthChange?()
    }
}

/// Compiled blocking rules. Compiled once per launch.
@MainActor
final class ContentRules {
    static let shared = ContentRules()

    struct Lists {
        /// Blocks all loads except data: and about:.
        let blockAll: WKContentRuleList
        /// The same, but allows images (after "Show images"). Styles, fonts and the rest are still blocked.
        let imagesOnly: WKContentRuleList
    }

    private var task: Task<Lists, any Error>?

    func lists() async throws -> Lists {
        if let task { return try await task.value }
        let task = Task { try await Self.compile() }
        self.task = task
        do {
            return try await task.value
        } catch {
            self.task = nil
            throw error
        }
    }

    // WebKit rules have no "|" in regular expressions: each scheme is a separate rule.
    private static func compile() async throws -> Lists {
        let store = WKContentRuleListStore.default()!
        let blockAll = """
            [
              {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
              {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
              {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}}
            ]
            """
        let imagesOnly = """
            [
              {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
              {"trigger": {"url-filter": "^https?://", "resource-type": ["image"]},
               "action": {"type": "ignore-previous-rules"}},
              {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
              {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}}
            ]
            """
        guard let block = try await store.compileContentRuleList(forIdentifier: "zestmail.block-all",
                                                                 encodedContentRuleList: blockAll),
              let images = try await store.compileContentRuleList(forIdentifier: "zestmail.images-only",
                                                                  encodedContentRuleList: imagesOnly)
        else { throw CocoaError(.featureUnsupported) }
        return Lists(blockAll: block, imagesOnly: images)
    }
}
