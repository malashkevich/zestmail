import AppKit
import SwiftUI
import WebKit
import ZestMime
import ZestStore

/// Shows the prepared HTML of a message. Protection: JavaScript is off, storage is not persisted to disk,
/// baseURL is empty, all network loads are blocked by content rules (images only after "Show images"), any
/// navigation is cancelled, http/https links open in the system, mailto links in our compose window. The content height is measured after
/// loading (by an app script in a separate world, message scripts are still off) and reported outside: the card
/// grows with the message.
///
/// The next message is loaded into the same web view: a new one costs more than the message itself. Until its page has been
/// painted, the view is transparent, so the previous message never shows through.
struct MessageWebView: NSViewRepresentable {
    let message: MessageID
    /// nil means the message is still being prepared: the previous page stays, unseen.
    let html: String?
    let allowRemoteImages: Bool
    let openMailLink: (MailtoURL) -> Void
    /// The content height and the HTML it refers to (what is really on the screen).
    var onContentHeight: (CGFloat, String) -> Void = { _, _ in }

    /// The first message should not wait for its web view.
    static func prepare() { WebViewPool.shared.refill() }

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
        context.coordinator.show(html, of: message, allowRemoteImages: allowRemoteImages, in: webView)
    }

    static func dismantleNSView(_ webView: EmbeddedWebView, coordinator: Coordinator) {
        coordinator.cancel()
        WebViewPool.shared.giveBack(webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private var message: MessageID?
        /// The page that is loaded or being loaded.
        private var shown: (html: String, allowRemoteImages: Bool)?
        /// The page belongs to the message the view is about now. Otherwise nothing is reported about it.
        private var isWanted = false
        private var loadTask: Task<Void, Never>?
        private var pendingHTML: String?
        private var navigation: WKNavigation?
        /// Only our own loads are allowed, each of them once.
        private var expectedLoads = 0
        /// The load that waits for the empty page, see `load`.
        private var afterEmptyPage: (() -> Void)?
        /// Whose page the web view has, and what it may load.
        private var page: (message: MessageID?, allowsRemoteImages: Bool)?
        /// The page takes the place of another one, which stays in the view until this one is painted.
        private var replacesPage = false
        /// A page whose process has died is loaded again, but only once.
        private var hasReloaded = false
        var onContentHeight: (CGFloat, String) -> Void = { _, _ in }
        var openMailLink: (MailtoURL) -> Void = { _ in }
        /// The HTML whose loading has finished.
        private var displayedHTML: String?

        func show(_ html: String?, of message: MessageID, allowRemoteImages: Bool, in webView: EmbeddedWebView) {
            if message != self.message {
                self.message = message
                leavePage()
                webView.leaveMessage()
            }
            guard let html else { return leavePage() }
            let wasWanted = isWanted
            isWanted = true
            if let shown, shown.html == html, shown.allowRemoteImages == allowRemoteImages {
                // Back to the message whose page is still here, or another message with the same page.
                if !wasWanted { measure(webView) }
                return
            }
            hasReloaded = false
            load(html, allowRemoteImages: allowRemoteImages, in: webView)
        }

        private func leavePage() {
            isWanted = false
            PageReports.shared.leave(self)
        }

        private func load(_ html: String, allowRemoteImages: Bool, in webView: WKWebView) {
            shown = (html, allowRemoteImages)
            // What is still on its way does not matter any more.
            displayedHTML = nil; navigation = nil; afterEmptyPage = nil
            let message = message
            loadTask?.cancel()
            PageReports.shared.begin(self)
            loadTask = Task { [weak self, weak webView] in
                do {
                    let rules = try await ContentRules.shared.lists()
                    guard !Task.isCancelled, let self, let webView else { return }
                    pendingHTML = html
                    replacesPage = page != nil
                    let start = { [weak self, weak webView] in
                        guard let self, let webView else { return }
                        let controller = webView.configuration.userContentController
                        controller.removeAllContentRuleLists()
                        controller.add(allowRemoteImages ? rules.imagesOnly : rules.blockAll)
                        page = (message, allowRemoteImages)
                        navigate(webView, to: html)
                    }
                    // The rules are those of the view, not of the page: another message must not get the permission even for the
                    // moment before its page is gone.
                    if allowRemoteImages, let page, page.message != message, !page.allowsRemoteImages {
                        afterEmptyPage = start
                        navigate(webView, to: "")
                    } else {
                        start()
                    }
                } catch {
                    // Without the blocking rules the message is not shown: better empty than a leak.
                    NSLog("ZestMail: content rule lists failed to compile: %@", String(describing: error))
                    guard !Task.isCancelled, let self, let webView else { return }
                    pendingHTML = html
                    replacesPage = page != nil
                    page = (message, false)
                    navigate(webView, to: Self.rulesErrorPage)
                }
            }
        }

        private func navigate(_ webView: WKWebView, to html: String) {
            expectedLoads += 1
            navigation = webView.loadHTMLString(html, baseURL: nil)
        }

        func cancel() {
            loadTask?.cancel()
            afterEmptyPage = nil
            leavePage()
        }

        /// The document height. Take the height of body (the document is never smaller than the viewport,
        /// otherwise the card would never shrink), but also account for what overflows body.
        ///
        /// The page that replaces another one is reported after it has been painted.
        func measure(_ webView: WKWebView) {
            let script = """
                var painted = false;
                if (waits) {
                  await new Promise(function(done) {
                    requestAnimationFrame(function() { setTimeout(function() { painted = true; done(); }, 0); });
                    setTimeout(done, 300);
                  });
                }
                var body = document.body, root = document.documentElement;
                if (!body || !root) { return [0, painted]; }
                var height = Math.max(body.scrollHeight, body.getBoundingClientRect().height);
                if (root.scrollHeight > window.innerHeight + 1) { height = Math.max(height, root.scrollHeight); }
                return [Math.ceil(height), painted];
                """
            // Until the new page has loaded there is nothing to measure: the height would be that of the
            // previous message.
            guard let html = displayedHTML, isWanted else { return }
            PageReports.shared.begin(self)
            // Nothing is painted while the window is covered.
            let waits = replacesPage && webView.window?.occlusionState.contains(.visible) == true
            webView.callAsyncJavaScript(script, arguments: ["waits": waits], in: nil, in: .defaultClient) { [weak self, weak webView] result in
                guard let self, self.displayedHTML == html, self.isWanted else { return }
                guard case let .success(value) = result, let values = value as? [NSNumber], values.count == 2, values[0].doubleValue > 0 else {
                    return PageReports.shared.finish(self)
                }
                if values[1].boolValue { self.replacesPage = false }
                PageReports.shared.finish(self) { [weak self] in
                    guard let self, let webView, self.displayedHTML == html, self.isWanted else { return }
                    if self.replacesPage { self.uncoverWhenPainted(webView) } else { webView.alphaValue = 1 }
                    self.onContentHeight(CGFloat(values[0].doubleValue), html)
                }
            }
        }

        /// The height is known, but the view may still have the picture of the previous page: its window was covered. The next frame comes
        /// when the window can be seen again.
        private func uncoverWhenPainted(_ webView: WKWebView) {
            guard let html = displayedHTML else { return }
            let script = "await new Promise(function(done) { requestAnimationFrame(function() { setTimeout(done, 0); }); });"
            webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { [weak self, weak webView] result in
                guard let self, let webView, case .success = result, self.displayedHTML == html, self.isWanted else { return }
                self.replacesPage = false
                webView.alphaValue = 1
            }
        }

        // MARK: WKNavigationDelegate

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // A reused view may still be finishing its empty page.
            guard navigation === self.navigation else { return }
            if let start = afterEmptyPage {
                afterEmptyPage = nil
                page = nil
                return start()
            }
            expectedLoads = 0
            displayedHTML = pendingHTML
            measure(webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
            if expectedLoads > 0, isMainFrame, navigationAction.navigationType == .other,
               url?.absoluteString == "about:blank" {
                expectedLoads -= 1
                decisionHandler(.allow)
                return
            }
            if navigationAction.navigationType == .linkActivated, let url {
                open(url)
            }
            decisionHandler(.cancel)
        }

        /// The view outlives its messages, and the system may take its process while nobody looks.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            let last = shown
            shown = nil; page = nil; displayedHTML = nil; afterEmptyPage = nil
            expectedLoads = 0
            guard isWanted, !hasReloaded, let last else { return }
            hasReloaded = true
            load(last.html, allowRemoteImages: last.allowRemoteImages, in: webView)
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

/// The heights of the pages of a conversation, reported together: each report alone would lay out the whole window again.
@MainActor
private final class PageReports {
    static let shared = PageReports()
    /// How long the first page waits for the others.
    private static let patience: Duration = .milliseconds(40)
    private var busy: Set<ObjectIdentifier> = []
    private var ready: [ObjectIdentifier: () -> Void] = [:]
    private var deadline: Task<Void, Never>?

    /// The page is loading or being measured.
    func begin(_ page: AnyObject) { busy.insert(ObjectIdentifier(page)) }

    /// - Parameter report: called now if no other page is about to come, otherwise together with it.
    func finish(_ page: AnyObject, _ report: (() -> Void)? = nil) {
        busy.remove(ObjectIdentifier(page))
        if let report { ready[ObjectIdentifier(page)] = report }
        if busy.isEmpty { flush() } else { flushLater() }
    }

    /// The page is gone from the screen. SwiftUI is in the middle of an update: the others are not reported right away.
    func leave(_ page: AnyObject) {
        busy.remove(ObjectIdentifier(page))
        ready[ObjectIdentifier(page)] = nil
        flushLater()
    }

    private func flushLater() {
        guard !ready.isEmpty, deadline == nil else { return }
        deadline = Task {
            try? await Task.sleep(for: Self.patience)
            if !Task.isCancelled { flush() }
        }
    }

    private func flush() {
        deadline?.cancel(); deadline = nil
        let reports = ready.values
        ready = [:]
        for report in reports { report() }
    }
}

/// Spare web views. A new one starts a process of its own, which takes longer than drawing a message, and a
/// conversation needs several at once.
@MainActor
private final class WebViewPool {
    static let shared = WebViewPool()
    private static let spareCount = 5, maximum = 8
    private var spare: [EmbeddedWebView] = []
    private var refilling: Task<Void, Never>?

    func take() -> EmbeddedWebView {
        let webView = spare.popLast() ?? Self.make()
        refill()
        return webView
    }

    /// Prepares the next ones when the main thread is free. By then the views of the previous conversation are usually back, and there
    /// is nothing to make.
    func refill() {
        guard refilling == nil, spare.count < Self.spareCount else { return }
        refilling = Task {
            defer { refilling = nil }
            try? await Task.sleep(for: .seconds(1))
            while spare.count < Self.spareCount {
                let next = Self.make()
                // The process starts with the first page.
                next.loadHTMLString("", baseURL: nil)
                spare.insert(next, at: 0)
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The message leaves the view before it waits for another one.
    func giveBack(_ webView: EmbeddedWebView) {
        webView.stopLoading()
        webView.onWidthChange = nil
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        guard spare.count < Self.maximum else { return }
        webView.leaveMessage()
        webView.configuration.userContentController.removeAllContentRuleLists()
        webView.loadHTMLString("", baseURL: nil)
        Task {
            // SwiftUI is still taking the view out of the window.
            try? await Task.sleep(for: .milliseconds(100))
            webView.removeFromSuperview()
            spare.append(webView)
        }
    }

    /// The configuration of the first view. The next ones take only the process pool from it: a new pool looks through all fonts of
    /// the Mac on the main thread. Every view still has a process of its own.
    private static var first: WKWebViewConfiguration?

    private static func make() -> EmbeddedWebView {
        let configuration = (first?.copy() as? WKWebViewConfiguration) ?? WKWebViewConfiguration()
        // Everything else is the view's own, above all the rules about what may be loaded.
        configuration.userContentController = WKUserContentController()
        configuration.preferences = WKPreferences()
        configuration.defaultWebpagePreferences = WKWebpagePreferences()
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
        if first == nil { first = webView.configuration }
        return webView
    }
}

/// WKWebView inside a scrollable card: hands vertical scrolling to the outer ScrollView and keeps horizontal
/// scrolling (wide messages) for itself; reports a width change so that the height is measured again.
final class EmbeddedWebView: WKWebView {
    var onWidthChange: (() -> Void)?
    private var measuredWidth: CGFloat = 0

    /// What belonged to the message goes with it: the page, unseen from now on, the zoom, the keyboard.
    func leaveMessage() {
        alphaValue = 0
        if magnification != 1 { magnification = 1 }
        if let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) { window.makeFirstResponder(nil) }
    }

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
