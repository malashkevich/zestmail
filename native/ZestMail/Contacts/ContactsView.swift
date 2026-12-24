import SwiftUI
import ZestCore
import ZestStore

/// The contacts window (⌥⌘3): the people of all mailboxes on the left, the chosen one on the right.
struct ContactsView: View {
    static let windowID = "contacts"
    static let size = CGSize(width: 820, height: 580)
    private static let listWidth: CGFloat = 290

    let model: AppModel

    var body: some View {
        Group {
            if let contacts = model.contacts, model.session != nil {
                window(contacts)
            } else {
                StateMessage(systemImage: "person.crop.circle", title: "No contacts yet", message: "Sign in to a mailbox to see its contacts.")
                    .background(Theme.Palette.card)
            }
        }
        .ignoresSafeArea()
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        .tint(Theme.Palette.accent)
        .navigationTitle("Contacts")
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }

    private func window(_ contacts: ContactsModel) -> some View {
        HStack(spacing: 0) {
            ContactList(model: model, contacts: contacts)
                .frame(width: Self.listWidth)
                .background(Theme.Palette.listBackground)
            Hairline(vertical: true)
            VStack(spacing: 0) {
                WindowDragArea().frame(height: SettingsLayout.titleBarHeight)
                if let person = contacts.selected {
                    PersonCard(model: model, contacts: contacts, person: person)
                        .id(person.id)
                } else {
                    StateMessage(systemImage: "person.crop.circle", title: contacts.query.isEmpty ? "No contacts yet" : "No one found")
                }
            }
            .background(Theme.Palette.card)
        }
        .sheet(item: Binding { contacts.form } set: { contacts.form = $0 }) { form in
            ContactEditor(contacts: contacts, sessions: model.sessions, form: form)
        }
        .alert("Couldn’t change the contact", isPresented: Binding { contacts.problem != nil } set: { if !$0 { contacts.problem = nil } }) {
        } message: {
            Text(contacts.problem ?? "")
        }
    }
}

// MARK: - The list

private struct ContactList: View {
    let model: AppModel
    @Bindable var contacts: ContactsModel

    @FocusState private var isSearching: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Beside the traffic lights.
            HStack {
                Spacer()
                PlainIconButton(systemImage: "plus", help: "New Contact") {
                    if let account = model.session?.accountID { contacts.create(in: account) }
                }
            }
            .padding(.trailing, Theme.Space.s)
            .frame(height: SettingsLayout.titleBarHeight)
            .background { WindowDragArea() }
            search
                .padding(.horizontal, Theme.Space.m)
                .padding(.bottom, Theme.Space.m)
            Hairline()
            ForEach(notices) { notice in
                HStack(spacing: Theme.Space.s) {
                    Text(notice.text)
                        .font(Theme.Font.small)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let action = notice.action {
                        Button(action) {
                            model.showMainWindow()
                            model.signInAgain(to: notice.session)
                        }
                        .buttonStyle(SubtleButtonStyle())
                        .fixedSize()
                    }
                }
                .padding(.horizontal, Theme.Space.m)
                .padding(.vertical, Theme.Space.s)
                .background(Theme.Palette.sectionBar)
                Hairline()
            }
            list
        }
    }

    private var search: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.Palette.textTertiary)
            TextField("Search Contacts", text: $contacts.query, prompt: Text("Search contacts").foregroundStyle(Theme.Palette.textTertiary))
                .textFieldStyle(.plain)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .focused($isSearching)
                .onKeyPress(.downArrow) { contacts.select(1); return .handled }
                .onKeyPress(.upArrow) { contacts.select(-1); return .handled }
                .onKeyPress(.escape) { contacts.query = ""; return .handled }
        }
        .padding(.horizontal, 9)
        .fieldChrome(isFocused: isSearching)
    }

    private var list: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    rows(contacts.saved)
                    let collected = contacts.collected
                    if !collected.isEmpty {
                        Text("Also from your mail")
                            .font(Theme.Font.sectionTitle)
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .padding(.horizontal, Theme.Space.s)
                            .padding(.top, Theme.Space.m)
                            .padding(.bottom, Theme.Space.xs)
                            .accessibilityAddTraits(.isHeader)
                        rows(collected)
                    }
                }
                .padding(Theme.Space.s)
            }
            .onChange(of: contacts.selected?.id) { _, id in if let id { scroll.scrollTo(id) } }
        }
    }

    private func rows(_ people: [AddressBookPerson]) -> some View {
        ForEach(people) { person in
            ContactRow(person: person, isSelected: person.id == contacts.selected?.id, isVIP: model.isVIP(person.emails)) {
                contacts.selection = person.id
            }
        }
    }

    private struct Notice: Identifiable {
        let session: MailSession
        let text: String
        var action: String?
        var id: AccountID { session.accountID }
    }

    private var notices: [Notice] {
        model.sessions.compactMap { session in
            switch contacts.statuses[session.accountID]?.contactsProblem {
            case .accessNeeded:
                Notice(session: session, text: "\(session.name.text) is signed in without access to its contacts.", action: "Grant Access")
            case .signInNeeded:
                Notice(session: session, text: "Sign in to \(session.name.text) again to update its contacts.", action: "Sign In")
            case let .unavailable(reason):
                Notice(session: session, text: "The contacts of \(session.name.text) are unavailable. \(reason)")
            case .offline, .failed, nil: nil
            }
        }
    }
}

private struct ContactRow: View {
    let person: AddressBookPerson
    let isSelected: Bool
    let isVIP: Bool
    let choose: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Theme.Space.s + Theme.Space.xxs) {
                SenderAvatar(address: EmailAddress(name: person.name, email: person.emails.first ?? ""), size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(person.displayName)
                        .font(Theme.Font.bodyMedium)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    if person.name != nil, let email = person.emails.first {
                        Text(email)
                            .font(Theme.Font.small)
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 0)
                if isVIP {
                    Image(systemName: "star.fill")
                        .font(Theme.Font.smallIcon)
                        .foregroundStyle(Theme.Palette.flag)
                        .accessibilityLabel("VIP")
                }
            }
            .padding(.horizontal, Theme.Space.s)
            .frame(height: 44)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                .fill(isSelected ? Theme.Palette.accentSoft : isHovered ? Theme.Palette.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - The person

private struct PersonCard: View {
    let model: AppModel
    let contacts: ContactsModel
    let person: AddressBookPerson

    @State private var isRemoving = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                header
                SettingsSection("Addresses") {
                    ForEach(person.emails, id: \.self) { email in
                        HStack {
                            Text(email)
                                .font(Theme.Font.body)
                                .foregroundStyle(Theme.Palette.textPrimary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: Theme.Space.s)
                            PlainIconButton(systemImage: "square.and.pencil", help: "Write to \(email)") { write(to: email) }
                        }
                        .frame(height: 38)
                    }
                }
                if !person.note.isEmpty {
                    SettingsSection("Note") {
                        Text(person.note)
                            .font(Theme.Font.body)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .textSelection(.enabled)
                            .settingsRow()
                    }
                }
                conversations
                SettingsNote(origin)
            }
            .padding(.horizontal, SettingsLayout.contentPadding)
            .padding(.top, Theme.Space.s)
            .padding(.bottom, Theme.Space.xxl)
        }
        .scrollBounceBehavior(.basedOnSize)
        .confirmationDialog("Delete \(person.displayName)?", isPresented: $isRemoving) {
            Button("Delete", role: .destructive) { contacts.remove(person.primary) }
        } message: {
            Text("The contact is on this Mac only, so it can’t be restored.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            HStack(spacing: Theme.Space.l) {
                SenderAvatar(address: EmailAddress(name: person.name, email: person.emails.first ?? ""), size: 56)
                Text(person.displayName)
                    .font(Theme.Font.readerTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
            }
            HStack(spacing: Theme.Space.s) {
                Button("New Message") { if let email = person.emails.first { write(to: email) } }
                    .buttonStyle(ZestButtonStyle())
                    .disabled(person.emails.isEmpty)
                let isVIP = model.isVIP(person.emails)
                Button(isVIP ? "Remove from VIPs" : "Make VIP") { model.setVIP(person.emails, !isVIP) }
                    .buttonStyle(SubtleButtonStyle(height: 30))
                PersonPolicyMenu(model: model, emails: person.emails)
                Button("Edit") { contacts.edit(person) }
                    .buttonStyle(SubtleButtonStyle(height: 30))
                if person.primary.isEdited, person.primary.kind != .local {
                    Button("Undo My Changes") { contacts.restore(person.primary) }
                        .buttonStyle(SubtleButtonStyle(height: 30))
                        .help("Back to the name and the addresses on the server")
                }
                if person.primary.kind == .local {
                    Button("Delete…") { isRemoving = true }
                        .buttonStyle(SubtleButtonStyle(tint: Theme.Palette.danger, height: 30))
                }
            }
        }
    }

    @ViewBuilder private var conversations: some View {
        SettingsSection("Recent Conversations") {
            if let found = contacts.person.conversations {
                if found.isEmpty { SettingsNote("Nothing in the mail on this Mac.").settingsRow() }
                ForEach(found) { conversation in
                    ConversationRow(conversation: conversation, mailbox: mailbox(of: conversation)) { model.open(conversation) }
                }
            }
        }
    }

    /// Only when there are several to tell apart.
    private func mailbox(of conversation: PersonConversation) -> String? {
        model.sessions.count > 1 ? model.sessions.first { $0.accountID == conversation.accountID }?.name.text : nil
    }

    private func write(to email: String) {
        model.session?.compose(to: EmailAddress(name: person.name, email: email))
    }

    private var origin: String {
        let mailbox = model.sessions.first { $0.accountID == person.primary.accountID }?.name.text ?? ""
        return switch person.primary.kind {
        case .local: "This contact is on this Mac only."
        case .saved where person.primary.isEdited, .other where person.primary.isEdited:
            "From \(mailbox), with changes that are on this Mac only."
        case .saved: "From the contacts of \(mailbox)."
        case .other: "Collected by \(mailbox) from your mail."
        }
    }
}

private struct ConversationRow: View {
    let conversation: PersonConversation
    let mailbox: String?
    let open: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(conversation.row.subject.isEmpty ? "(No subject)" : conversation.row.subject)
                        .font(Theme.Font.bodyMedium)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text([mailbox, conversation.row.preview].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(Theme.Font.small)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Text(MailFormat.listDate(conversation.row.date))
                    .font(Theme.Font.meta)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(.vertical, Theme.Space.s + Theme.Space.xxs)
            .background(isHovered ? Theme.Palette.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Editing

private struct ContactEditor: View {
    let contacts: ContactsModel
    let sessions: [MailSession]
    @State var form: ContactForm

    @FocusState private var focus: Field?
    private enum Field { case name, emails, note }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(form.contact == nil ? "New Contact" : "Edit Contact")
                    .font(Theme.Font.conversationTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                SettingsNote(form.contact == nil || form.contact?.kind == .local ? "The contact stays on this Mac. It isn’t added to the server."
                             : "Your changes stay on this Mac. The contact on the server doesn’t change.")
            }
            field("Name") {
                TextField("Name", text: $form.name)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .focused($focus, equals: .name)
                    .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                    .frame(height: SettingsLayout.controlHeight)
                    .settingsField(isFocused: focus == .name)
                    .accessibilityLabel("Name")
            }
            field("Email addresses, one per line") { area($form.emails, .emails, label: "Email addresses", height: 64) }
            field("Note") { area($form.note, .note, label: "Note", height: 76) }
            if let problem = contacts.form?.problem {
                Text(problem).font(Theme.Font.small).foregroundStyle(Theme.Palette.danger)
            }
            HStack {
                Spacer()
                Button("Cancel") { contacts.form = nil }
                    .buttonStyle(SubtleButtonStyle(height: 30))
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await contacts.save(form) } }
                    .buttonStyle(ZestButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .font(Theme.Font.body)
        .foregroundStyle(Theme.Palette.textPrimary)
        .padding(Theme.Space.xl)
        .frame(width: 420)
        .background(Theme.Palette.card)
        .onAppear { focus = .name }
    }

    private func field(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(title).font(Theme.Font.smallMedium).foregroundStyle(Theme.Palette.textSecondary)
            content()
        }
    }

    private func area(_ text: Binding<String>, _ field: Field, label: String, height: CGFloat) -> some View {
        TextEditor(text: text)
            .scrollContentBackground(.hidden)
            .focused($focus, equals: field)
            .padding(.horizontal, Theme.Space.xs)
            .padding(.vertical, Theme.Space.s)
            .frame(height: height)
            .settingsField(isFocused: focus == field)
            .accessibilityLabel(label)
    }
}
