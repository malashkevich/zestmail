import AppKit
import SwiftUI
import ZestCore

/// The recipient field: address tokens with suggestions from the correspondence.
struct RecipientField: NSViewRepresentable {
    @Binding var addresses: [EmailAddress]
    let label: String
    let suggest: @MainActor (String) -> [EmailAddress]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> GrowingTokenField {
        let field = GrowingTokenField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        // The token is drawn by the system (a pill); only its text is ours.
        field.font = .systemFont(ofSize: 12.5, weight: .medium)
        field.textColor = NSColor(Theme.Palette.textPrimary)
        field.tokenStyle = .rounded
        field.tokenizingCharacterSet = CharacterSet(charactersIn: ",;\n")
        field.completionDelay = 0.05
        field.delegate = context.coordinator
        field.setAccessibilityLabel(label)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: GrowingTokenField, context: Context) {
        context.coordinator.parent = self
        // Don't write our own change back: it would lose the cursor position.
        guard context.coordinator.shown != addresses else { return }
        context.coordinator.shown = addresses
        field.objectValue = addresses.map(Token.init)
        field.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: GrowingTokenField, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: nsView.height(for: width))
    }

    /// NSTokenField stores objects; a struct in `representedObject` would lose equality.
    final class Token: NSObject {
        let address: EmailAddress
        init(_ address: EmailAddress) { self.address = address }
        override func isEqual(_ object: Any?) -> Bool { (object as? Token)?.address == address }
        override var hash: Int { address.hashValue }
    }

    @MainActor
    final class Coordinator: NSObject, NSTokenFieldDelegate {
        var parent: RecipientField
        var shown: [EmailAddress] = []
        init(_ parent: RecipientField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) { read(notification) }
        func controlTextDidEndEditing(_ notification: Notification) { read(notification) }

        private func read(_ notification: Notification) {
            guard let field = notification.object as? GrowingTokenField else { return }
            let values = field.objectValue as? [Any] ?? []
            let addresses = values.flatMap { value -> [EmailAddress] in
                if let token = value as? Token { return [token.address] }
                return (value as? String).map(EmailAddress.parseList) ?? []
            }
            field.invalidateIntrinsicContentSize()
            guard addresses != shown else { return }
            shown = addresses
            parent.addresses = addresses
        }

        func tokenField(_ field: NSTokenField, completionsForSubstring text: String, indexOfToken: Int,
                        indexOfSelectedItem selected: UnsafeMutablePointer<Int>?) -> [Any]? {
            let options = parent.suggest(text).map(MailFormat.fullAddress)
            // The first suggestion is selected by itself only if it continues what was typed; otherwise it
            // would replace the text.
            selected?.pointee = options.first?.lowercased().hasPrefix(text.lowercased()) == true ? 0 : -1
            return options
        }

        func tokenField(_ field: NSTokenField, representedObjectForEditing text: String) -> Any? {
            let address = EmailAddress(parsing: text)
            guard !address.isValid else { return Token(address) }
            // Only a name was typed: substitute the person if there is just one.
            let options = parent.suggest(text)
            return Token(options.count == 1 ? options[0] : address)
        }

        func tokenField(_ field: NSTokenField, displayStringForRepresentedObject object: Any) -> String? {
            (object as? Token)?.address.displayName ?? object as? String
        }

        func tokenField(_ field: NSTokenField, editingStringForRepresentedObject object: Any) -> String? {
            (object as? Token).map { MailFormat.fullAddress($0.address) } ?? object as? String
        }

        func tokenField(_ field: NSTokenField, shouldAdd tokens: [Any], at index: Int) -> [Any] {
            // A pasted address list comes as one string if it is separated by spaces inside names.
            DispatchQueue.main.async { [weak self, weak field] in
                guard let field else { return }
                self?.read(Notification(name: NSControl.textDidChangeNotification, object: field))
            }
            return tokens
        }

        func tokenField(_ field: NSTokenField, writeRepresentedObjects objects: [Any], to pasteboard: NSPasteboard) -> Bool {
            let text = objects.compactMap { ($0 as? Token).map { MailFormat.fullAddress($0.address) } }.joined(separator: ", ")
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }

        func tokenField(_ field: NSTokenField, readFrom pasteboard: NSPasteboard) -> [Any]? {
            pasteboard.string(forType: .string).map { EmailAddress.parseList($0).map(Token.init) }
        }
    }
}

/// Grows downwards when the tokens don't fit on one line.
final class GrowingTokenField: NSTokenField {
    func height(for width: CGFloat) -> CGFloat {
        let bounds = NSRect(x: 0, y: 0, width: width, height: 10_000)
        return max(22, ceil(cell?.cellSize(forBounds: bounds).height ?? 22))
    }
}
