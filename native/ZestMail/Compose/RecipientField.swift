import AppKit
import SwiftUI
import ZestCore

/// The recipient field: people as chips, then the text being typed, with suggestions from the correspondence under it.
struct RecipientField: View {
    @Binding var addresses: [EmailAddress]
    let label: String
    /// Other fields of the same message an address can be moved to.
    var moves: [Move] = []
    let suggest: @MainActor (String) -> [EmailAddress]

    struct Move {
        var title: String
        var action: (EmailAddress) -> Void
    }

    @State private var entry = RecipientEntry()

    var body: some View {
        ChipFlow {
            ForEach(Array(addresses.enumerated()), id: \.offset) { index, address in
                RecipientChip(entry: entry, index: index, address: address, isSelected: entry.selected.contains(index), moves: moves)
            }
            RecipientTextField(entry: entry, addresses: $addresses, label: label, text: entry.text, options: entry.options, suggest: suggest)
                .layoutValue(key: ChipFlow.NeededWidth.self, value: RecipientTextField.width(of: entry.text))
        }
        .contentShape(Rectangle())
        .onTapGesture { entry.focus() }
    }
}

// MARK: - A chip

private struct RecipientChip: View {
    let entry: RecipientEntry
    let index: Int
    let address: EmailAddress
    let isSelected: Bool
    let moves: [RecipientField.Move]

    @State private var isHovered = false

    var body: some View {
        let isValid = address.isValid
        HStack(spacing: 6) {
            if isValid {
                SenderAvatar(address: address, size: 18)
            } else {
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 13)).foregroundStyle(Theme.Palette.danger)
                    .frame(width: 18, height: 18)
            }
            Text(address.displayName)
                .font(Theme.Font.bodyMedium)
                .foregroundStyle(isValid ? Theme.Palette.textPrimary : Theme.Palette.danger)
                .lineLimit(1)
                .truncationMode(.middle)
            Button { entry.remove(index) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14) }
                .buttonStyle(TextButtonStyle())
                .help("Remove \(address.displayName)")
                .accessibilityLabel("Remove \(address.displayName)")
        }
        .padding(.leading, 3)
        .padding(.trailing, 6)
        .frame(height: ChipFlow.lineHeight)
        .background(Capsule(style: .circular).fill(isSelected ? Theme.Palette.accentSoft : isHovered ? Theme.Palette.controlHover : Theme.Palette.control))
        .overlay(Capsule(style: .circular).strokeBorder(edge(isValid: isValid), lineWidth: 1))
        .contentShape(Capsule(style: .circular))
        .trackingHover($isHovered)
        .gesture(TapGesture(count: 2).onEnded { entry.edit(index) })
        .simultaneousGesture(TapGesture().onEnded { entry.select(index) })
        .contextMenu {
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(address.email, forType: .string)
            }
            Button("Edit") { entry.edit(index) }
            if !moves.isEmpty {
                Divider()
                ForEach(moves, id: \.title) { move in
                    Button("Move to \(move.title)") {
                        entry.remove(index)
                        move.action(address)
                    }
                }
            }
            Divider()
            Button("Remove") { entry.remove(index) }
        }
        .help(isValid ? MailFormat.fullAddress(address) : "“\(address.email)” isn’t a valid email address")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(MailFormat.fullAddress(address))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func edge(isValid: Bool) -> Color {
        isSelected ? Theme.Palette.accentEdge : isValid ? Theme.Palette.hairlineStrong : Theme.Palette.danger.opacity(0.5)
    }
}

/// Chips one after another, on as many lines as they need. The last view is the text field: it takes the rest of its line.
private struct ChipFlow: Layout {
    static let lineHeight: CGFloat = 24
    private static let spacing: CGFloat = 5
    /// Where text of the body size stands in a line: the labels beside the field are aligned with it.
    private static let baseline: CGFloat = 16.5

    struct NeededWidth: LayoutValueKey { static let defaultValue: CGFloat = 0 }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 300
        return CGSize(width: width, height: frames(in: width, subviews).last?.maxY ?? Self.lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(in: bounds.width, subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: frame.width, height: nil))
        }
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                           cache: inout ()) -> CGFloat? {
        guide == .firstTextBaseline ? bounds.minY + Self.baseline : nil
    }

    private func frames(in width: CGFloat, _ subviews: Subviews) -> [CGRect] {
        var origin = CGPoint.zero, frames: [CGRect] = []
        for (index, view) in subviews.enumerated() {
            let isField = index == subviews.count - 1
            let needed = min(isField ? view[NeededWidth.self] : ceil(view.sizeThatFits(ProposedViewSize(width: width, height: nil)).width), width)
            if origin.x > 0, origin.x + needed > width { origin = CGPoint(x: 0, y: origin.y + Self.lineHeight + Self.spacing) }
            frames.append(CGRect(x: origin.x, y: origin.y, width: isField ? width - origin.x : needed, height: Self.lineHeight))
            origin.x += needed + Self.spacing
        }
        return frames
    }
}

// MARK: - The text

/// AppKit's own field: it tells about ⌫, the arrows, ⇥ and losing the cursor, which the field of SwiftUI keeps to itself.
private struct RecipientTextField: NSViewRepresentable {
    let entry: RecipientEntry
    @Binding var addresses: [EmailAddress]
    let label: String
    // The values are here for the view to be updated when they change.
    let text: String
    let options: [EmailAddress]
    let suggest: @MainActor (String) -> [EmailAddress]

    private static let font = NSFont.systemFont(ofSize: 13)

    /// Little while there is no text, so that the cursor stays on the line of the last chip.
    static func width(of text: String) -> CGFloat {
        max(40, ceil((text as NSString).size(withAttributes: [.font: font]).width) + 12)
    }

    func makeCoordinator() -> Coordinator { Coordinator(entry) }

    func makeNSView(context: Context) -> RecipientInput {
        let field = RecipientInput()
        field.entry = entry
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Self.font
        field.textColor = NSColor(Theme.Palette.textPrimary)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel(label)
        entry.focus = { [weak field] in
            guard let field, field.currentEditor() == nil else { return }
            field.window?.makeFirstResponder(field)
        }
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: RecipientInput, context: Context) {
        entry.addresses = $addresses
        entry.suggest = suggest
        field.isEnabled = context.environment.isEnabled
        context.coordinator.update()
    }

    static func dismantleNSView(_ field: RecipientInput, coordinator: Coordinator) { coordinator.suggestions.hide() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RecipientInput, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? Self.width(of: text), height: ceil(nsView.intrinsicContentSize.height))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let entry: RecipientEntry
        let suggestions: SuggestionsWindow
        weak var field: RecipientInput?

        init(_ entry: RecipientEntry) {
            self.entry = entry
            suggestions = SuggestionsWindow(entry)
        }

        /// The field and the suggestions follow the entry.
        func update() {
            guard let field else { return }
            if field.stringValue != entry.text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
                field.stringValue = entry.text
                field.currentEditor()?.selectedRange = NSRange(location: (entry.text as NSString).length, length: 0)
            }
            // After the layout: the field may be about to move to another line.
            DispatchQueue.main.async { [weak self] in
                guard let self, let field = self.field else { return }
                self.suggestions.update(under: field)
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            // Letters still being composed are not text yet.
            guard let field, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            entry.type(field.stringValue)
            update()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            entry.end()
            update()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            let isHandled = switch command {
            case #selector(NSResponder.insertNewline): entry.enter()
            case #selector(NSResponder.moveUp): entry.moveHighlight(-1)
            case #selector(NSResponder.moveDown): entry.moveHighlight(1)
            case #selector(NSResponder.cancelOperation): entry.escape()
            case #selector(NSResponder.deleteBackward): entry.deleteBackward()
            case #selector(NSResponder.deleteForward) where !entry.selected.isEmpty: entry.deleteBackward()
            case #selector(NSResponder.moveLeft): entry.moveSelection(-1)
            case #selector(NSResponder.moveRight): entry.moveSelection(1)
            // The address is taken and the cursor goes on to the next field.
            case #selector(NSResponder.insertTab): { _ = entry.enter(); return false }()
            default: false
            }
            update()
            return isHandled
        }
    }
}

final class RecipientInput: NSTextField {
    weak var entry: RecipientEntry?

    /// ⌘A, ⌘C and ⌘X are about the chips while nothing is typed.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if currentEditor() != nil, let entry, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command {
            switch event.charactersIgnoringModifiers {
            case "a" where entry.selectAll(): return true
            case "c", "x":
                guard let text = entry.selectedText else { break }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                if event.charactersIgnoringModifiers == "x" { entry.removeSelected() }
                return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Suggestions

/// The suggestions are in a window of their own: they reach past the edges of a small one, and lie over the editor's web view. It
/// never takes the cursor from the field.
@MainActor
private final class SuggestionsWindow {
    private static let width: CGFloat = 320
    private let entry: RecipientEntry
    private var panel: NSPanel?
    private var observer: (any NSObjectProtocol)?

    init(_ entry: RecipientEntry) { self.entry = entry }

    func update(under field: NSTextField) {
        guard !entry.options.isEmpty, field.currentEditor() != nil, let parent = field.window else { return hide() }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let height = CGFloat(entry.options.count) * SuggestionList.rowHeight + 2 * SuggestionList.inset
        let place = parent.convertToScreen(field.convert(field.bounds, to: nil))
        var frame = NSRect(x: place.minX - Theme.Space.s, y: place.minY - 8 - height, width: Self.width, height: height)
        if let screen = parent.screen?.visibleFrame {
            frame.origin.x = min(frame.origin.x, screen.maxX - frame.width)
            if frame.minY < screen.minY { frame.origin.y = place.maxY + 8 }
        }
        panel.setFrame(frame, display: true)
        guard panel.parent == nil else { return }
        parent.addChildWindow(panel, ordered: .above)
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: parent, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.entry.dismissOptions()
                self?.hide()
            }
        }
    }

    func hide() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = ClickThroughHost(rootView: SuggestionList(entry: entry))
        return panel
    }

    /// The window is never the key one, and its first click must count.
    private final class ClickThroughHost: NSHostingView<SuggestionList> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

private struct SuggestionList: View {
    static let rowHeight: CGFloat = 44
    static let inset: CGFloat = 5

    let entry: RecipientEntry

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(entry.options.enumerated()), id: \.element) { index, person in
                Button { entry.accept(person) } label: { row(person, isHighlighted: index == entry.highlighted) }
                    .buttonStyle(.plain)
                    .onHover { if $0 { entry.highlight(index) } }
            }
        }
        .padding(Self.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.large).fill(Theme.Palette.control))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large).strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        .accessibilityLabel("Suggestions")
    }

    private func row(_ person: EmailAddress, isHighlighted: Bool) -> some View {
        HStack(spacing: 10) {
            SenderAvatar(address: person, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(person.displayName).font(Theme.Font.bodyMedium).foregroundStyle(Theme.Palette.textPrimary)
                if person.displayName != person.email {
                    Text(person.email).font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.s)
        .frame(height: Self.rowHeight)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(isHighlighted ? Theme.Palette.accentSoft : .clear))
        .contentShape(Rectangle())
    }
}
