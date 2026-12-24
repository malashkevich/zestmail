import AppKit
import SwiftUI
import ZestMime

/// The text of the raw message.
struct MessageSource: Sendable {
    var text: String
    /// Only the beginning is shown: the rest is attachments nobody reads as text.
    var isCut = false

    private static let limit = 2_000_000

    @concurrent
    static func read(_ file: URL, headersOnly: Bool) async throws -> MessageSource {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        if headersOnly { return MessageSource(text: MessageHeaders.text(of: data)) }
        let part = data.prefix(limit)
        // Old messages may be in any encoding: every byte is a letter in Latin-1. The cut may go through a character.
        let isUTF8 = String(data: data, encoding: .utf8) != nil
        let text = isUTF8 ? String(decoding: part, as: UTF8.self) : String(data: part, encoding: .isoLatin1) ?? ""
        return MessageSource(text: text.replacingOccurrences(of: "\r\n", with: "\n"), isCut: part.count < data.count)
    }
}

/// The windows with sources. Each is on its own: the message may be closed or even deleted.
@MainActor
final class SourceWindows: NSObject, NSWindowDelegate {
    static let shared = SourceWindows()
    private(set) var windows: [NSWindow] = []

    func show(_ source: MessageSource, subject: String, headersOnly: Bool) {
        let window = SourceNSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: headersOnly ? 480 : 620),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 260)
        window.title = (headersOnly ? "Headers" : "Source") + (subject.isEmpty ? "" : " — \(subject)")
        window.delegate = self
        let textView = SourceTextView.make(source.text)
        window.textView = textView
        window.contentView = NSHostingView(rootView: SourceView(source: source, textView: textView))
        if let last = windows.last {
            window.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 24, y: last.frame.maxY - 24))
        } else {
            window.center()
        }
        windows.append(window)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
    }

    func windowWillClose(_ notification: Notification) {
        windows.removeAll { $0 === notification.object as? NSWindow }
    }
}

/// The app has no Find menu, so the window knows the keys itself.
private final class SourceNSWindow: NSWindow {
    weak var textView: NSTextView?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let action: NSTextFinder.Action? = switch (event.charactersIgnoringModifiers?.lowercased(), event.modifierFlags.intersection([.command, .shift, .option, .control])) {
        case ("f", .command): .showFindInterface
        case ("g", .command): .nextMatch
        case ("g", [.command, .shift]): .previousMatch
        default: nil
        }
        guard let action, let textView else { return super.performKeyEquivalent(with: event) }
        SourceTextView.find(action, in: textView)
        return true
    }
}

@MainActor
private enum SourceTextView {
    static func make(_ text: String) -> NSTextView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return NSTextView() }
        view.isEditable = false
        view.isRichText = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        view.textColor = .labelColor
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 12, height: 12)
        // A source can have a million characters: only what is on the screen is laid out.
        view.layoutManager?.allowsNonContiguousLayout = true
        view.string = text
        scroll.drawsBackground = false
        return view
    }

    static func find(_ action: NSTextFinder.Action, in view: NSTextView) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        view.performTextFinderAction(item)
    }
}

private struct SourceView: View {
    let source: MessageSource
    let textView: NSTextView

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.s) {
                if source.isCut {
                    Text("Only the beginning is shown. Save the original to see all of it.")
                        .font(Theme.Font.small)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                Spacer(minLength: 0)
                Button("Find") { SourceTextView.find(.showFindInterface, in: textView) }
                    .buttonStyle(SubtleButtonStyle())
                    .help(ActionHint.text("Find", key: "⌘F"))
                Button("Copy All") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(source.text, forType: .string)
                }
                .buttonStyle(SubtleButtonStyle())
            }
            .padding(.horizontal, Theme.Space.m)
            .padding(.vertical, Theme.Space.s)
            Hairline()
            SourceText(textView: textView)
        }
        .background(Theme.Palette.canvas)
    }
}

private struct SourceText: NSViewRepresentable {
    let textView: NSTextView
    func makeNSView(context: Context) -> NSView { textView.enclosingScrollView ?? textView }
    func updateNSView(_ view: NSView, context: Context) {}
}
