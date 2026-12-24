import AppKit
import SwiftUI
import WebKit

/// The state of the formatting buttons at the cursor.
struct EditorFormat: Equatable {
    var bold = false, italic = false, underline = false
    var bulletList = false, orderedList = false, blockquote = false
    var link = ""
    /// There is a signature with a layout of its own, which can be replaced but not edited.
    var hasLaidOutSignature = false
}

/// The message text editor: TipTap in WKWebView.
///
/// The protection is the same as in the reader: page JavaScript is off, the network is closed by content rules,
/// navigation is cancelled. The editor script is ours, from the app's resources, and runs in a separate world.
@MainActor
final class EditorController: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    /// What is being written. A signature in the settings has no block around it, unlike the one in a message.
    enum Mode: String { case message, signature }
    enum Command: String { case toggleBold, toggleItalic, toggleUnderline, toggleBulletList, toggleOrderedList, toggleBlockquote }

    let webView: ComposeWebView
    var onChange: (String) -> Void = { _ in }
    var onFormat: (EditorFormat) -> Void = { _ in }
    var onQuoteRemoved: () -> Void = {}
    var onProblem: (String) -> Void = { _ in }

    private static let world = WKContentWorld.world(name: "zestmail.editor")
    private let html: String
    private let quote: String?
    private let mode: Mode
    private var expectingLoad = false
    private(set) var isReady = false
    private var wantsFocus = false

    init(html: String, quote: String? = nil, mode: Mode = .message) {
        self.html = html
        self.quote = quote
        self.mode = mode
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        webView = ComposeWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsLinkPreview = false
        webView.underPageBackgroundColor = .readerCard
        configuration.userContentController.add(WeakHandler(self), contentWorld: Self.world, name: "editor")
        load()
    }

    private func load() {
        guard let url = Bundle.main.url(forResource: "editor.bundle", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8) else {
            onProblem("The editor couldn’t be loaded.")
            return
        }
        Task {
            do {
                let rules = try await ContentRules.shared.lists()
                let controller = webView.configuration.userContentController
                controller.add(rules.blockAll)
                controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                                                      in: Self.world))
                expectingLoad = true
                webView.loadHTMLString(Self.page, baseURL: nil)
            } catch {
                onProblem("The editor couldn’t be loaded.")
            }
        }
    }

    // MARK: - Commands

    /// The current text. nil means the user has not changed it.
    func currentHTML() async -> String? {
        guard isReady else { return nil }
        return await call("return zest.html()")
    }

    func run(_ command: Command) { Task { await call("zest.run(command)", ["command": command.rawValue]) } }
    func setLink(_ url: String) { Task { await call("zest.link(url)", ["url": url]) } }
    /// Puts the signature in the place of the one in the message, or at its end. nil removes it.
    func setSignature(_ html: String?) async {
        // It may be chosen before the page has loaded.
        for _ in 0..<100 where !isReady { try? await Task.sleep(for: .milliseconds(50)) }
        await call("zest.setSignature(html)", ["html": html ?? ""])
    }
    func insert(_ html: String) async { await call("zest.insert(html)", ["html": html]) }

    func focus() {
        guard isReady else { return wantsFocus = true }
        webView.window?.makeFirstResponder(webView)
        Task { await call("zest.focus()") }
    }

    @discardableResult
    private func call(_ script: String, _ arguments: [String: String] = [:]) async -> String? {
        do {
            return try await webView.callAsyncJavaScript(script, arguments: arguments, contentWorld: Self.world) as? String
        } catch {
            // Message content does not get into the log.
            NSLog("ZestMail: editor call failed (%@)", (error as NSError).domain)
            return nil
        }
    }

    // MARK: - Events

    fileprivate func receive(_ body: Any) {
        guard let body = body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "change": if let html = body["html"] as? String { onChange(html) }
        case "quoteRemoved": onQuoteRemoved()
        case "problem": onProblem(body["text"] as? String ?? "")
        case "state":
            func flag(_ name: String) -> Bool { body[name] as? Bool ?? false }
            onFormat(EditorFormat(bold: flag("bold"), italic: flag("italic"), underline: flag("underline"),
                                  bulletList: flag("bulletList"), orderedList: flag("orderedList"),
                                  blockquote: flag("blockquote"), link: body["link"] as? String ?? "",
                                  hasLaidOutSignature: flag("hasLayout")))
        default: break
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        receive(message.body)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task {
            guard await call("zest.init(html, quote, mode); return 'ok'",
                             ["html": html, "quote": quote ?? "", "mode": mode.rawValue]) == "ok" else {
                return onProblem("The editor couldn’t be loaded.")
            }
            isReady = true
            if wantsFocus { focus() }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let isOurs = expectingLoad && action.request.url?.absoluteString == "about:blank"
        expectingLoad = false
        decisionHandler(isOurs ? .allow : .cancel)
    }

    /// WKUserContentController holds the handler strongly; without a proxy the editor would live forever.
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: EditorController?
        init(_ target: EditorController) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.receive(message.body)
        }
    }

    private static let page = """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <style>
        :root { color-scheme: light dark; --text: #111411; --card: #fff; --dim: #6b726a; --line: #dcdfd8; --accent: #2f5800; }
        @media (prefers-color-scheme: dark) { :root { --text: #f5f7f2; --card: #1f231f; --dim: #878e86; --line: #343a34; --accent: #c9ee55; } }
        html, body { margin: 0; background: var(--card); color: var(--text); font: 14px/1.5 -apple-system, sans-serif; }
        body { min-height: 100vh; display: flex; flex-direction: column; }
        #editor { flex: 1; padding: 14px 20px; cursor: text; }
        .tiptap { outline: none; overflow-wrap: anywhere; }
        .tiptap p { margin: 0; }
        .tiptap ul, .tiptap ol { margin: 4px 0; padding-left: 24px; }
        .tiptap blockquote { margin: 4px 0; padding-left: 12px; border-left: 2px solid var(--line); }
        .tiptap a { color: var(--accent); }
        .tiptap img { max-width: 100%; }
        .tiptap img.ProseMirror-selectednode { outline: 2px solid var(--accent); }
        .tiptap pre { white-space: pre-wrap; font: 12px ui-monospace, monospace; }
        .tiptap p.is-editor-empty:first-child::before { content: attr(data-placeholder); color: var(--dim); float: left; height: 0; pointer-events: none; }
        /* Laid out by someone else, like the quote: on white. */
        @media (prefers-color-scheme: dark) { .zest-signature[contenteditable="false"] { background: #fff; color: #222; color-scheme: light; padding: 8px; border-radius: 6px; } }
        .zest-signature.ProseMirror-selectednode { outline: 2px solid var(--accent); }
        /* Nothing is loaded from the network here, so an image from the web shows as a tile. */
        .zest-signature img:not([src^="data:"]) { min-width: 32px; min-height: 32px; background: var(--line); border-radius: 4px; }
        #quote { padding: 0 20px 16px; }
        #quote button { font: 600 11px -apple-system; color: var(--dim); background: none; border: 1px solid var(--line); border-radius: 4px; padding: 1px 7px; margin-right: 6px; }
        /* The quote is someone else's message with its own colors: it stays on white in the dark theme too. */
        #quote .quoted { margin-top: 10px; padding: 10px; background: #fff; color: #222; color-scheme: light; border-radius: 6px; overflow-x: auto; }
        #quote img { max-width: 100%; }
        [hidden] { display: none !important; }
        </style></head><body><div id="editor"></div><div id="quote"></div></body></html>
        """
}

/// Files dropped on the text become attachments; any other dragging is the editor's business.
final class ComposeWebView: WKWebView {
    var onFiles: ([URL]) -> Void = { _ in }

    private func files(_ sender: any NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        files(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        files(sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        files(sender).isEmpty ? super.prepareForDragOperation(sender) : true
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = files(sender)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        onFiles(urls)
        return true
    }
}

struct EditorView: NSViewRepresentable {
    let controller: EditorController
    func makeNSView(context: Context) -> ComposeWebView { controller.webView }
    func updateNSView(_ view: ComposeWebView, context: Context) {}
}
