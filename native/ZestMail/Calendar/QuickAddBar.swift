import AppKit
import SwiftUI
import ZestCore
import ZestStore

/// The bar under the header where an event is typed as a line of text, with what was understood below the field.
struct QuickAddBar: View {
    let calendar: CalendarModel
    let quickAdd: QuickAddModel

    @State private var isFocused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.Space.s) {
                QuickAddField(model: quickAdd, isEnabled: quickAdd.canCreate, isFocused: $isFocused)
                    .padding(.horizontal, 9)
                    .fieldChrome(isFocused: isFocused)
                    .opacity(quickAdd.canCreate ? 1 : 0.6)
                    .help(quickAdd.canCreate ? "" : CalendarEditor.noCalendar)
                Button("Details…") { quickAdd.openDetails() }
                    .buttonStyle(SubtleButtonStyle())
                    .help(ActionHint.text("Open in the Editor", key: "⌥⏎"))
                    .disabled(!quickAdd.canCreate)
                    .opacity(quickAdd.canCreate ? 1 : 0.5)
                Button("Add") { Task { await quickAdd.submit() } }
                    .buttonStyle(ZestButtonStyle())
                    .help(ActionHint.text("Add Event", key: "⏎"))
                    .disabled(!canSubmit)
                    .opacity(canSubmit ? 1 : 0.5)
                PlainIconButton(systemImage: "xmark", help: ActionHint.text("Close", key: "Esc")) { quickAdd.close() }
            }
            .fixedSize(horizontal: false, vertical: true)
            understood
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(1)
                .padding(.leading, 9)
                .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.top, 10)
        .padding(.bottom, Theme.Space.s)
        .background(Theme.Palette.sectionBar)
    }

    private var canSubmit: Bool { quickAdd.canCreate && quickAdd.result != nil && !quickAdd.isSaving }

    @ViewBuilder
    private var understood: some View {
        if !quickAdd.canCreate {
            Text(CalendarEditor.noCalendar)
        } else if let result = quickAdd.result {
            HStack(spacing: Theme.Space.l) {
                piece("clock", when(result.time))
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .layoutPriority(2)
                if let repeats = EventCard.repeats(result.recurrence) { piece("repeat", repeats).layoutPriority(1) }
                if let location = result.location { piece("mappin.and.ellipse", location) }
                if let target = quickAdd.target { CalendarLabel(item: target) }
            }
            .accessibilityElement(children: .combine)
        } else {
            Text("Type what, when and where: a day, an hour, “every week”, a place.")
                .foregroundStyle(Theme.Palette.textTertiary)
        }
    }

    private func when(_ time: EventTime) -> String {
        EventText.when(time, calendar.calendar, showsOtherYear: true) + (time.isAllDay ? " · All day" : "")
    }

    private func piece(_ systemImage: String, _ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage).font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.textTertiary).accessibilityHidden(true)
            Text(text).monospacedDigit()
        }
        .help(text)
    }
}

/// The field itself. AppKit, because SwiftUI cannot colour parts of a text while it is being edited.
private struct QuickAddField: NSViewRepresentable {
    let model: QuickAddModel
    let isEnabled: Bool
    @Binding var isFocused: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Self.font
        field.textColor = Self.color
        field.placeholderAttributedString = NSAttributedString(string: "Lunch with Maya tomorrow at 1pm", attributes: [
            .font: Self.font, .foregroundColor: NSColor(Theme.Palette.textTertiary),
        ])
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.setAccessibilityLabel("Quick Add")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        let coordinator = context.coordinator
        field.onWindow = { [weak coordinator, weak field] in if let field { coordinator?.focusIfNeeded(field) } }
        field.onFocus = { [weak coordinator, weak field] in if let field { coordinator?.focused(field) } }
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        field.isEnabled = isEnabled
        let editor = field.currentEditor() as? NSTextView
        if editor?.hasMarkedText() != true, (editor?.string ?? field.stringValue) != model.text { field.stringValue = model.text }
        Self.mark(field, model.result?.recognized ?? [], in: model.text)
        coordinator.request = model.focusRequest
        coordinator.focusIfNeeded(field)
    }

    private static let font = NSFont.systemFont(ofSize: 13)
    private static let color = NSColor(Theme.Palette.textPrimary)

    /// Colours what was understood.
    fileprivate static func mark(_ field: NSTextField, _ ranges: [Range<String.Index>], in text: String) {
        func paint(_ string: NSMutableAttributedString) {
            string.setAttributes([.font: font, .foregroundColor: color], range: NSRange(location: 0, length: string.length))
            for range in ranges {
                string.addAttributes([.foregroundColor: NSColor(Theme.Palette.accentText), .backgroundColor: NSColor(Theme.Palette.accentSoft)],
                                     range: NSRange(range, in: text))
            }
        }
        if let editor = field.currentEditor() as? NSTextView {
            // Letters being composed by an input method have a look of their own.
            guard !editor.hasMarkedText(), let storage = editor.textStorage, storage.string == text else { return }
            storage.beginEditing()
            paint(storage)
            storage.endEditing()
            // The next letter starts plain, whatever is to the left of it.
            editor.typingAttributes = [.font: font, .foregroundColor: color]
        } else if field.stringValue == text, !text.isEmpty {
            let string = NSMutableAttributedString(string: text)
            paint(string)
            field.attributedStringValue = string
        }
    }

    final class Field: NSTextField {
        var onWindow: () -> Void = {}
        var onFocus: () -> Void = {}

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { onWindow() }
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            onFocus()
            return true
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickAddField
        var request = 0
        /// The request that has been met.
        private var met = 0

        init(_ parent: QuickAddField) { self.parent = parent }

        /// The field may not be in the window yet, or there may be no calendar yet to add to.
        func focusIfNeeded(_ field: NSTextField) {
            guard request != met, field.window != nil, field.isEnabled else { return }
            met = request
            // Not in the middle of an update of the views.
            DispatchQueue.main.async { [weak field] in
                guard let field, field.currentEditor() == nil else { return }
                field.window?.makeFirstResponder(field)
            }
        }

        func focused(_ field: NSTextField) {
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field, field.currentEditor() != nil else { return }
                parent.isFocused = true
                QuickAddField.mark(field, parent.model.result?.recognized ?? [], in: parent.model.text)
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.model.text = field.stringValue
            QuickAddField.mark(field, parent.model.result?.recognized ?? [], in: parent.model.text)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            parent.isFocused = false
            guard let field = notification.object as? NSTextField else { return }
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field else { return }
                QuickAddField.mark(field, parent.model.result?.recognized ?? [], in: parent.model.text)
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            let model = parent.model
            switch command {
            case #selector(NSResponder.insertNewline(_:)): Task { await model.submit() }
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)): model.openDetails()   // ⌥⏎
            case #selector(NSResponder.cancelOperation(_:)): model.close()
            default: return false
            }
            return true
        }
    }
}
