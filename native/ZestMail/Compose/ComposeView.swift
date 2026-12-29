import SwiftUI
import ZestCore
import ZestStore

struct ComposeActions {
    var send: () -> Void
    /// The other of "Send" and "Send & Archive".
    var sendOtherwise: () -> Void
    var sendLater: (Date) -> Void
    var attach: () -> Void
    var discard: () -> Void
    var titleChanged: (String) -> Void
}

/// The content of the compose window: recipients, subject, attachments, text and the action bar at the bottom.
struct ComposeView: View {
    @Bindable var model: ComposeModel
    let actions: ComposeActions
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            row("From") {
                if model.senders.settings.identities.count > 1 || model.identity == nil {
                    SenderMenu(model: model)
                } else {
                    Text(model.from.text)
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            row("To") {
                RecipientField(addresses: $model.to, label: "To", moves: [move("Cc", \.cc), move("Bcc", \.bcc)], suggest: model.suggest)
                if !model.showsCopies {
                    Button("Cc Bcc") { withMotion(Motion.standard) { model.showsCopies = true } }
                        .buttonStyle(TextButtonStyle())
                        .font(Theme.Font.smallMedium)
                        .help("Show Cc and Bcc")
                }
            }
            if model.showsCopies {
                row("Cc") { RecipientField(addresses: $model.cc, label: "Cc", moves: [move("To", \.to), move("Bcc", \.bcc)], suggest: model.suggest) }.transition(.reveal)
                row("Bcc") { RecipientField(addresses: $model.bcc, label: "Bcc", moves: [move("To", \.to), move("Cc", \.cc)], suggest: model.suggest) }.transition(.reveal)
            }
            row("Subject") {
                TextField("Subject", text: $model.subject, prompt: Text(""))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(Theme.Font.bodyMedium)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .onKeyPress(.tab) {
                        model.editor.focus()
                        return .handled
                    }
            }
            // The room for a bar is made at once, so that the text is not laid out for every frame; the bar fades in there.
            ZStack { if !model.attachments.isEmpty { attachments.transition(.reveal) } }
                .motion(Motion.standard, value: model.attachments.map(\.id))
            EditorView(controller: model.editor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ZStack { if let problem = model.problem { problemBar(problem).transition(.opacity) } }
                .motion(Motion.standard, value: model.problem)
            Hairline()
            toolbar
        }
        .background(Theme.Palette.card)
        .overlay {
            Rectangle().strokeBorder(Theme.Palette.accent, lineWidth: 2).allowsHitTesting(false)
                .opacity(isTargeted ? 1 : 0)
                .motion(Motion.quick, value: isTargeted)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            model.attach(files)
            return !files.isEmpty
        } isTargeted: { isTargeted = $0 }
        .onChange(of: model.title) { _, title in actions.titleChanged(title) }
        .disabled(model.isSending)
    }

    private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Text(label)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: 48, alignment: .leading)
            content()
        }
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, 7)
        .frame(minHeight: 38)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func move(_ title: String, _ field: ReferenceWritableKeyPath<ComposeModel, [EmailAddress]>) -> RecipientField.Move {
        .init(title: title) { address in
            if field != \.to { withMotion(Motion.standard) { model.showsCopies = true } }
            if !model[keyPath: field].contains(where: { $0.email.lowercased() == address.email.lowercased() }) { model[keyPath: field].append(address) }
        }
    }

    private var attachments: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(model.attachments) { file in
                    HStack(spacing: 6) {
                        Image(systemName: "paperclip")
                            .font(Theme.Font.smallIcon)
                            .foregroundStyle(Theme.Palette.textTertiary)
                        Text(file.filename).foregroundStyle(Theme.Palette.textPrimary)
                            .lineLimit(1).truncationMode(.middle).frame(maxWidth: 200)
                        Text(MailFormat.byteCount(file.size)).foregroundStyle(Theme.Palette.textTertiary)
                        Button { model.removeAttachment(file) } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        }
                        .buttonStyle(TextButtonStyle(text: Theme.Palette.textSecondary))
                        .help("Remove \(file.filename)")
                        .accessibilityLabel("Remove \(file.filename)")
                    }
                    .font(Theme.Font.smallMedium)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(Theme.Palette.field))
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .padding(.horizontal, Theme.Space.xl)
            .padding(.vertical, Theme.Space.s)
        }
        .scrollIndicators(.never)
        .fixedSize(horizontal: false, vertical: true)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func problemBar(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.Palette.flag)
            Text(text).foregroundStyle(Theme.Palette.textPrimary)
            Spacer(minLength: 0)
        }
        .font(Theme.Font.small)
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, Theme.Space.s)
        .background(Theme.Palette.sectionBar)
        .overlay(alignment: .top) { Hairline() }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            tools(isNarrow: false)
            tools(isNarrow: true)
        }
    }

    private func tools(isNarrow: Bool) -> some View {
        HStack(spacing: Theme.Space.xs) {
            HStack(spacing: 2) {
                Button(action: actions.send) {
                    Label {
                        Text(model.isSending ? "Sending…" : sendTitle(archiving: model.archivesByDefault))
                    } icon: {
                        if model.isSending { ActivityRing(tint: Theme.Palette.onZest, size: 13) } else { Image(systemName: "paperplane.fill") }
                    }
                    .lineLimit(1)
                }
                .buttonStyle(ZestButtonStyle())
                .help(ActionHint.text(sendTitle(archiving: model.archivesByDefault), key: "⌘⏎"))
                // One that may have been sent already goes out exactly as it was, or not at all.
                if !model.mayHaveBeenSent { SendLaterButton(model: model, send: actions.sendLater) }
            }
            .fixedSize()
            .motion(Motion.standard, value: model.isSending)
            if model.canArchive, isNarrow {
                ComposeToolButton(systemImage: model.archivesByDefault ? "paperplane" : "archivebox",
                                  help: ActionHint.text(sendTitle(archiving: !model.archivesByDefault), key: "⇧⌘⏎"), action: actions.sendOtherwise)
            } else if model.canArchive {
                Button(sendTitle(archiving: !model.archivesByDefault), action: actions.sendOtherwise)
                    .buttonStyle(SubtleButtonStyle(height: 30))
                    .fixedSize()
                    .help(ActionHint.text(sendTitle(archiving: !model.archivesByDefault), key: "⇧⌘⏎"))
            }
            ReminderButton(model: model)
            Spacer().frame(width: Theme.Space.xs)
            tool("bold", "Bold", "⌘B", model.format.bold, .toggleBold)
            tool("italic", "Italic", "⌘I", model.format.italic, .toggleItalic)
            tool("underline", "Underline", "⌘U", model.format.underline, .toggleUnderline)
            tool("list.bullet", "Bulleted List", nil, model.format.bulletList, .toggleBulletList)
            tool("list.number", "Numbered List", nil, model.format.orderedList, .toggleOrderedList)
            tool("text.quote", "Quote", nil, model.format.blockquote, .toggleBlockquote)
            LinkButton(current: model.format.link) { model.editor.setLink($0) }
            Spacer(minLength: 0)
            if !model.senders.settings.signatures.isEmpty { SignatureMenu(model: model) }
            ComposeToolButton(systemImage: "paperclip", help: "Attach Files", action: actions.attach)
            ComposeToolButton(systemImage: "trash", help: "Discard Draft", action: actions.discard)
        }
        .padding(.horizontal, Theme.Space.m)
        .frame(height: 48)
    }

    private func sendTitle(archiving: Bool) -> String { archiving ? "Send & Archive" : "Send" }

    private func tool(_ icon: String, _ title: String, _ key: String?, _ isOn: Bool, _ command: EditorController.Command) -> some View {
        ComposeToolButton(systemImage: icon, help: ActionHint.text(title, key: key), isOn: isOn) { model.editor.run(command) }
    }
}

/// The address in From, when there is more than one to choose from.
private struct SenderMenu: View {
    let model: ComposeModel

    var body: some View {
        let settings = model.senders.settings, identity = model.identity, text = identity.map { MailFormat.fullAddress(settings.address(of: $0)) } ?? model.sender ?? ""
        Menu {
            Picker("From", selection: Binding { identity?.id } set: { id in
                if let chosen = settings.identities.first(where: { $0.id == id }) { model.write(from: chosen) }
            }) {
                ForEach(settings.identities) { Text(MailFormat.fullAddress(settings.address(of: $0))).tag(Optional($0.id)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Text(text).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            .font(Theme.Font.body)
            .foregroundStyle(identity == nil ? Theme.Palette.danger : Theme.Palette.textSecondary)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(identity == nil ? "This address is no longer yours to write from. Choose another one." : "Choose the address to write from")
        .accessibilityLabel("From")
        .accessibilityValue(text)
    }
}

/// Puts another signature in the place of the one in the message.
private struct SignatureMenu: View {
    let model: ComposeModel

    @State private var isHovered = false

    private enum Choice: Hashable { case known(SignatureID?), other }

    var body: some View {
        Menu {
            Picker("Signature", selection: Binding { model.hasOtherSignature ? Choice.other : .known(model.signature) } set: { choice in
                guard case let .known(id) = choice else { return }
                model.sign(with: model.senders.settings.signatures.first { $0.id == id })
            }) {
                if model.hasOtherSignature { Text("As in the Draft").tag(Choice.other) }
                Text("No Signature").tag(Choice.known(nil))
                ForEach(model.senders.settings.signatures) { Text($0.name).tag(Choice.known($0.id)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "signature")
                .font(Theme.Font.icon)
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(isHovered ? Theme.Palette.hover : .clear))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .trackingHover($isHovered)
        .help("Signature")
        .accessibilityLabel("Signature")
    }
}

/// A flat icon button of the compose toolbar: no border, a fill on hover and while the format is on.
struct ComposeToolButton: View {
    let systemImage: String
    let help: String
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(Theme.Font.icon)
                // The bell of a reminder fills when there is one.
                .contentTransition(.symbolEffect(.replace, options: .speed(1.8)))
                .motion(Motion.confirm, value: systemImage)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(FlatButtonStyle(radius: 7, text: isOn ? Theme.Palette.accent : Theme.Palette.textSecondary,
                                     rest: isOn ? Theme.Palette.hover : .clear, hover: isOn ? Theme.Palette.pressed : Theme.Palette.hover))
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The primary action: a lime fill with dark text (Send, Sign In, Add Account). Lime is never a text colour.
struct ZestButtonStyle: ButtonStyle {
    var inset: CGFloat = 14

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.Palette.onZest)
            .padding(.horizontal, inset)
            .frame(height: 30)
            .modifier(LimeSurface(isPressed: configuration.isPressed))
    }
}

struct LinkButton: View {
    let current: String
    let apply: (String) -> Void
    @State private var isOpen = false
    @State private var url = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        ComposeToolButton(systemImage: "link", help: "Link", isOn: !current.isEmpty) {
            url = current
            isOpen = true
        }
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            HStack(spacing: Theme.Space.s) {
                TextField("Address", text: $url, prompt: Text("example.com").foregroundStyle(Theme.Palette.textTertiary))
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .focused($isFocused)
                    .padding(.horizontal, 10)
                    .frame(width: 240, height: 30)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.field))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                        .strokeBorder(isFocused ? Theme.Palette.accent : .clear, lineWidth: 1.5)
                        .motion(Motion.quick, value: isFocused))
                    .onSubmit(done)
                Button(url.isEmpty && !current.isEmpty ? "Remove" : "Apply", action: done)
                    .buttonStyle(ZestButtonStyle())
            }
            .padding(Theme.Space.m)
            .background(Theme.Palette.control)
        }
    }

    private func done() {
        isOpen = false
        let value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty || !current.isEmpty { apply(value) }
    }
}
