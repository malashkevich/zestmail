import AppKit
import PDFKit
import WebKit
import ZestCore
import ZestEngine
import ZestMime
import ZestStore

/// Turns messages into pages. Each one is a document of its own, the same as in the reader but for the light theme, with
/// the subject, the people and the date above. All of them end up in one PDF: it is what gets printed or saved.
@MainActor
enum MessagePrinter {
    struct Page: Sendable {
        var html: String
        var allowRemoteImages: Bool
    }

    enum Failure: LocalizedError {
        case notDrawn, noPages
        var errorDescription: String? {
            switch self {
            case .notDrawn: "The message couldn’t be prepared for printing."
            case .noPages: "There is nothing to print."
            }
        }
    }

    static func header(_ detail: MessageDetail) -> PrintedHeader {
        func list(_ label: String, _ people: [EmailAddress]) -> PrintedHeader.Line? {
            people.isEmpty ? nil : .init(label, people.map(MailFormat.fullAddress).joined(separator: ", "))
        }
        return PrintedHeader(title: detail.row.subject.isEmpty ? "(No subject)" : detail.row.subject,
                             lines: [list("From", detail.row.from), list("To", detail.row.to), list("Cc", detail.cc),
                                     .init("Date", MailFormat.fullDate(detail.row.date))].compactMap { $0 })
    }

    /// - Parameter withoutQuote: the messages above it in the conversation are printed too.
    @concurrent
    nonisolated static func page(_ detail: MessageDetail, header: PrintedHeader, allowRemoteImages: Bool, withoutQuote: Bool) async -> Page? {
        guard let message = ParsedMessage(detail) else { return nil }
        let options = RenderOptions(allowRemoteImages: allowRemoteImages, header: header)
        let rendered = withoutQuote ? MessageRenderer.renderParts(message, options: options, followsEarlier: true).message
            : MessageRenderer.render(message, options: options)
        return Page(html: rendered.html, allowRemoteImages: allowRemoteImages)
    }

    /// - Parameter window: printing needs one, even without a panel.
    static func pdf(of pages: [Page], printInfo: NSPrintInfo = .shared, in window: NSWindow) async throws -> PDFDocument {
        let result = PDFDocument()
        for page in pages {
            try Task.checkCancellation()
            let part = try await PageRenderer(printInfo: printInfo).pdf(of: page, in: window)
            for index in 0..<part.pageCount {
                if let sheet = part.page(at: index) { result.insert(sheet, at: result.pageCount) }
            }
        }
        guard result.pageCount > 0 else { throw Failure.noPages }
        return result
    }
}

/// One message on one web view. The protection is that of `MessageWebView`: no scripts, nothing but images from the
/// network, and those only if the reader shows them.
@MainActor
private final class PageRenderer: NSObject, WKNavigationDelegate {
    private let printInfo: NSPrintInfo
    private var loading: CheckedContinuation<Void, Never>?
    private var printing: CheckedContinuation<Bool, Never>?
    private var hasStarted = false

    init(printInfo: NSPrintInfo) {
        self.printInfo = printInfo
        super.init()
    }

    func pdf(of page: MessagePrinter.Page, in window: NSWindow) async throws -> PDFDocument {
        let info = NSPrintInfo(dictionary: printInfo.dictionary() as? [NSPrintInfo.AttributeKey: Any] ?? [:])
        info.topMargin = 36; info.bottomMargin = 36; info.leftMargin = 30; info.rightMargin = 30
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // The colours of a letter are part of it.
        configuration.preferences.shouldPrintBackgrounds = true
        let rules = try await ContentRules.shared.lists()
        configuration.userContentController.add(page.allowRemoteImages ? rules.imagesOnly : rules.blockAll)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 760, height: 1000), configuration: configuration)
        webView.navigationDelegate = self
        webView.appearance = NSAppearance(named: .aqua)
        await load(page.html, in: webView)

        let file = FileManager.default.temporaryDirectory.appending(path: "print-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        // Without a frame WebKit prints empty pages.
        operation.view?.frame = webView.bounds
        let isDone = await withCheckedContinuation { continuation in
            printing = continuation
            // Not `run()`: WebKit draws in another process and answers on this thread.
            operation.runModal(for: window, delegate: self, didRun: #selector(didRun(_:success:contextInfo:)), contextInfo: nil)
        }
        guard isDone, let data = try? Data(contentsOf: file), let document = PDFDocument(data: data) else { throw MessagePrinter.Failure.notDrawn }
        return document
    }

    private func load(_ html: String, in webView: WKWebView) async {
        // An image that never comes must not hold the message back.
        let limit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { self?.loaded() }
        }
        await withCheckedContinuation { continuation in
            loading = continuation
            webView.loadHTMLString(html, baseURL: nil)
        }
        limit.cancel()
    }

    private func loaded() {
        loading?.resume()
        loading = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { loaded() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { loaded() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loaded() }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // Our page and nothing after it.
        let isOurs = !hasStarted && navigationAction.navigationType == .other && navigationAction.request.url?.absoluteString == "about:blank"
        if isOurs { hasStarted = true }
        decisionHandler(isOurs ? .allow : .cancel)
    }

    @objc nonisolated private func didRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        // The message may come from the thread of the print job.
        Task { @MainActor in
            printing?.resume(returning: success)
            printing = nil
        }
    }
}
