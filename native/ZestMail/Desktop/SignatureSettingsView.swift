import Observation
import SwiftUI
import ZestCore
import ZestMime
import ZestStore

/// The addresses a mailbox writes from: the name in From, the default one, the signature of each.
struct SenderSettingsRows: View {
    let session: MailSession
    /// See `ContactsModel.serverSenders`.
    let isOnServer: Bool?

    @State private var form: IdentityForm?

    private var senders: SendersModel { session.senders }

    var body: some View {
        let identities = senders.settings.identities
        ForEach(identities) { identity in
            if let form, form.identity?.id == identity.id {
                IdentityEditor(session: session, form: form) { edit(nil) }
            } else {
                row(identity, isOnly: identities.count == 1)
            }
        }
        if isOnServer == false {
            if let form, form.identity == nil {
                IdentityEditor(session: session, form: form) { edit(nil) }
            } else {
                HStack {
                    Button("Add Address…") { edit(IdentityForm()) }.settingsButton()
                    Spacer()
                }
                .settingsRow()
            }
        }
    }

    /// nil: done.
    private func edit(_ form: IdentityForm?) { withMotion(Motion.standard) { self.form = form } }

    private func row(_ identity: SenderIdentity, isOnly: Bool) -> some View {
        // As it is in From, also when it is the account's.
        let name = senders.settings.name(of: identity)
        return HStack(spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Theme.Space.s) {
                    Text(identity.email)
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(identity.email)
                    if identity.isDefault, !isOnly {
                        Text("Default")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(Theme.Palette.field))
                    }
                }
                if let name { Text(name).font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary) }
            }
            Spacer(minLength: Theme.Space.s)
            if !senders.settings.signatures.isEmpty {
                SettingsMenu(title: "Signature of \(identity.email)", value: "Signature: \(choiceName(identity.signature))",
                             selection: Binding { identity.signature } set: { senders.setSignature($0, of: identity) }) {
                    ForEach(choices(for: identity), id: \.self) { Text(choiceName($0)) }
                }
            }
            // The name can be typed for any address; the default one of a mailbox that keeps them is chosen there.
            Menu {
                Button("Change Name…") { edit(IdentityForm(identity, in: senders.settings)) }
                if isOnServer == false, !identity.isDefault { Button("Make Default") { senders.makeDefault(identity) } }
                if identity.origin == .local { Button("Remove", role: .destructive) { senders.remove(identity) } }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(Theme.Palette.textSecondary)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .settingsButton()
            .fixedSize()
            .accessibilityLabel("Actions for \(identity.email)")
        }
        .settingsRow(hasDetail: name != nil)
    }

    private func choices(for identity: SenderIdentity) -> [SenderIdentity.SignatureChoice] {
        (identity.isDefault ? [] : [.automatic]) + [.none] + senders.settings.signatures.map { .chosen($0.id) }
    }

    private func choiceName(_ choice: SenderIdentity.SignatureChoice) -> String {
        switch choice {
        case .automatic: senders.settings.identities.first?.signature == .automatic ? "None" : "Same as default"
        case .none: "None"
        case let .chosen(id): senders.settings.signatures.first { $0.id == id }?.name ?? "None"
        }
    }
}

private struct IdentityForm {
    /// nil: a new address.
    var identity: SenderIdentity?
    var name = ""
    var email = ""

    init() {}
    init(_ identity: SenderIdentity, in settings: SenderSettings) {
        self.identity = identity
        name = (identity.origin == .account ? settings.accountName : identity.name) ?? ""
        email = identity.email
    }
}

private struct IdentityEditor: View {
    let session: MailSession
    @State var form: IdentityForm
    let close: () -> Void

    @State private var problem: String?
    @FocusState private var focus: Field?
    private enum Field { case name, email }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                field("Name", $form.name, .name)
                if form.identity == nil { field("name@example.com", $form.email, .email) }
                Button("Cancel", action: close).settingsButton()
                Button(form.identity == nil ? "Add" : "Save", action: save).settingsButton()
            }
            if let problem { Text(problem).font(Theme.Font.small).foregroundStyle(Theme.Palette.danger) }
            if form.identity == nil {
                SettingsNote("Your mail server has to allow this address, or it may refuse the message or change the address.")
            }
        }
        .settingsRow()
        .onAppear { focus = .name }
    }

    private func field(_ prompt: String, _ text: Binding<String>, _ field: Field) -> some View {
        TextField(prompt, text: text, prompt: Text(verbatim: prompt).foregroundStyle(Theme.Palette.textTertiary))
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(Theme.Font.body)
            .focused($focus, equals: field)
            .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
            .frame(height: SettingsLayout.controlHeight)
            .settingsField(isFocused: focus == field)
            .onSubmit(save)
            .accessibilityLabel(field == .name ? "Name in From" : "Address")
    }

    private func save() {
        if let identity = form.identity {
            session.senders.rename(identity, to: form.name)
        } else {
            let address = EmailAddress(parsing: form.email)
            guard address.isValid else { return problem = "“\(address.email)” isn’t a valid email address." }
            guard session.senders.settings.identity(address.email) == nil else { return problem = "\(address.email) is already in the list." }
            session.senders.addIdentity(name: form.name.isEmpty ? address.name ?? "" : form.name, email: address.email)
        }
        close()
    }
}

// MARK: - Signatures

/// The signatures of a mailbox: which one to edit, and the editor.
struct SignatureSettingsRows: View {
    let session: MailSession

    @State private var chosen: SignatureID?

    private var senders: SendersModel { session.senders }

    var body: some View {
        let signatures = senders.settings.signatures
        let signature = signatures.first { $0.id == chosen } ?? senders.settings.signature(of: senders.settings.defaultIdentity) ?? signatures.first
        HStack(spacing: Theme.Space.s) {
            if let signature {
                SettingsMenu("Signature to edit", selection: Binding { signature.id } set: { chosen = $0 }, choices: signatures.map(\.id)) { id in
                    signatures.first { $0.id == id }?.name ?? ""
                }
            } else {
                Text("No signatures").font(Theme.Font.body).foregroundStyle(Theme.Palette.textSecondary)
            }
            Spacer(minLength: Theme.Space.s)
            Button("New Signature") {
                Task { if let id = await senders.addSignature() { chosen = id } }
            }
            .settingsButton()
        }
        .settingsRow()
        if let signature {
            SignatureEditor(senders: senders, signature: signature)
                .id(signature.id)
        }
    }
}

/// A signature being edited. What is typed is saved at once.
@Observable @MainActor
final class SignatureEditorModel {
    let id: SignatureID
    var name: String { didSet { if name != oldValue { save() } } }
    private(set) var html: String
    private(set) var format = EditorFormat()
    var problem: String?
    let editor: EditorController

    @ObservationIgnored private let senders: SendersModel

    init(_ signature: MailSignature, senders: SendersModel) {
        id = signature.id
        name = signature.name
        html = signature.html
        self.senders = senders
        editor = EditorController(html: signature.html, mode: .signature)
        editor.onChange = { [weak self] in self?.typed($0) }
        editor.onFormat = { [weak self] in self?.format = $0 }
        editor.onProblem = { [weak self] in self?.problem = $0 }
    }

    private func typed(_ text: String) {
        guard text != html else { return }
        html = text
        save()
    }

    private func save() { senders.update(id, name: name, html: html) }

    /// The last letters may not have been reported yet.
    func finish() {
        Task { if let text = await editor.currentHTML() { typed(text) } }
    }
}

private struct SignatureEditor: View {
    let senders: SendersModel
    let signature: MailSignature

    @State private var model: SignatureEditorModel
    @State private var isRemoving = false
    @FocusState private var isNaming: Bool

    init(senders: SendersModel, signature: MailSignature) {
        self.senders = senders
        self.signature = signature
        _model = State(initialValue: SignatureEditorModel(signature, senders: senders))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                TextField("Name", text: $model.name)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .focused($isNaming)
                    .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                    .frame(width: 220, height: SettingsLayout.controlHeight)
                    .settingsField(isFocused: isNaming)
                    .accessibilityLabel("Name of the signature")
                Spacer(minLength: 0)
                tool("bold", "Bold", model.format.bold, .toggleBold)
                tool("italic", "Italic", model.format.italic, .toggleItalic)
                tool("underline", "Underline", model.format.underline, .toggleUnderline)
                LinkButton(current: model.format.link) { model.editor.setLink($0) }
            }
            EditorView(controller: model.editor)
                .id(ObjectIdentifier(model.editor))
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.medium))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
            if let note { SettingsNote(note) }
            if let problem = model.problem { Text(problem).font(Theme.Font.small).foregroundStyle(Theme.Palette.danger) }
            HStack(spacing: Theme.Space.s) {
                if signature.isEdited {
                    Button("Use the Server’s Version") { senders.restore(signature.id) }.settingsButton()
                }
                Button("Delete…") { isRemoving = true }.settingsButton(tint: Theme.Palette.danger)
            }
        }
        .padding(.vertical, Theme.Space.m)
        // Changed elsewhere: by the server, or back to the server's version.
        .onChange(of: signature) { _, new in
            if new.html != model.html { model = SignatureEditorModel(new, senders: senders) }
        }
        .onDisappear { model.finish() }
        .confirmationDialog("Delete “\(signature.name)”?", isPresented: $isRemoving) {
            Button("Delete", role: .destructive) { senders.removeSignature(signature.id) }
        } message: {
            Text(signature.isImported ? "It stays on the server, but isn’t used on this Mac anymore." : "You can’t undo this.")
        }
    }

    private var note: String? {
        let layout = model.format.hasLaidOutSignature
            ? "This signature has a layout that can’t be edited here. You can write around it, or delete it and write your own. Images from the web are sent, but not shown here." : nil
        let origin = !signature.isImported ? nil : signature.isEdited
            ? "Edited on this Mac: changes on the server no longer reach it."
            : "From the server. It follows the server until you edit it here."
        let parts = [origin, layout].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func tool(_ icon: String, _ title: String, _ isOn: Bool, _ command: EditorController.Command) -> some View {
        ComposeToolButton(systemImage: icon, help: title, isOn: isOn) { model.editor.run(command) }
    }
}
