import Observation
import ZestCore
import ZestEngine
import ZestSearch
import ZestStore

/// The address book of all mailboxes, and an engine per mailbox that keeps its contacts and sender addresses in step with
/// the server. The people are the same whichever mailbox is on the screen.
@Observable @MainActor
final class ContactsModel {
    /// By name.
    private(set) var people: [AddressBookPerson] = [] { didSet { peopleChanged() } }
    private(set) var statuses: [AccountID: PeopleStatus] = [:]
    /// Mailboxes whose addresses are set up on the server. The others have a list the user keeps by hand; a mailbox that is
    /// signed out is in neither.
    private(set) var serverSenders: [AccountID: Bool] = [:]

    var query = "" { didSet { if query != oldValue { selectFirstShown() } } }
    var selection: ContactID? {
        didSet {
            visitor = nil
            person.show(selected)
        }
    }
    /// Somebody who is not in the list, shown instead of the selected person.
    private(set) var visitor: EmailAddress?
    /// The contact being made or edited.
    var form: ContactForm?
    var problem: String?
    let person: PersonModel

    private var byAddress: [String: AddressBookPerson] = [:]
    @ObservationIgnored let store: Store
    @ObservationIgnored private var engines: [AccountID: PeopleEngine] = [:]
    @ObservationIgnored private var statusTasks: [AccountID: Task<Void, Never>] = [:]
    @ObservationIgnored private var observation: Task<Void, Never>?

    init(store: Store) {
        self.store = store
        person = PersonModel(store: store)
        observation = Task { [weak self] in
            do {
                for try await contacts in store.contacts().values {
                    guard let self, !Task.isCancelled else { return }
                    self.people = AddressBook.people(contacts)
                }
            } catch {}
        }
    }

    // MARK: - Synchronization

    /// - Parameter connected: nil: the mailbox is signed out. What is in the database stays.
    func attach(_ account: AccountID, to connected: ConnectedAccount?) {
        detach(account)
        guard let connected else { return }
        serverSenders[account] = connected.identities != nil
        guard connected.identities != nil || connected.profile != nil || connected.contacts != nil else { return }
        let engine = PeopleEngine(store: store, account: account, identities: connected.identities, profile: connected.profile,
                                  contacts: connected.contacts)
        engines[account] = engine
        statusTasks[account] = Task { [weak self] in
            for await status in engine.statuses() {
                guard let self, !Task.isCancelled else { return }
                self.statuses[account] = status
            }
        }
        Task { await engine.start() }
    }

    func detach(_ account: AccountID) {
        statusTasks.removeValue(forKey: account)?.cancel()
        statuses[account] = nil
        serverSenders[account] = nil
        if let engine = engines.removeValue(forKey: account) { Task { await engine.stop() } }
    }

    func refresh() {
        for engine in engines.values { Task { await engine.refresh() } }
    }

    // MARK: - The list

    var selected: AddressBookPerson? { people.first { $0.contacts.contains { $0.id == selection } } }
    /// The user's own contacts.
    var saved: [AddressBookPerson] { found.filter(\.isSaved) }
    /// Whom the server has collected from mail by itself.
    var collected: [AddressBookPerson] { found.filter { !$0.isSaved } }

    private var found: [AddressBookPerson] {
        let words = SearchText.fold(query).split(separator: " ")
        guard !words.isEmpty else { return people }
        return people.filter { person in
            let text = SearchText.fold(([person.name ?? "", person.note] + person.contacts.compactMap(\.name) + person.emails).joined(separator: " "))
            return words.allSatisfy { text.contains($0) }
        }
    }

    /// The neighbour in the list, as it is on the screen.
    func select(_ offset: Int) {
        let order = saved + collected
        guard !order.isEmpty else { return }
        let index = order.firstIndex { $0.id == selected?.id }
        selection = order[min(max((index ?? (offset > 0 ? -1 : order.count)) + offset, 0), order.count - 1)].id
    }

    private func selectFirstShown() {
        if query.isEmpty, selected != nil { return }
        selection = (saved.first ?? collected.first)?.id
    }

    /// Whom the address book has at this address.
    func person(with email: String) -> AddressBookPerson? { byAddress[Self.key(email)] }

    private static func key(_ email: String) -> String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// Anybody at all, not only a contact.
    func show(_ address: EmailAddress) {
        query = ""
        if let known = person(with: address.email) {
            selection = known.id
        } else {
            visitor = address
            person.show(address, contact: nil)
        }
    }

    private func peopleChanged() {
        byAddress = Dictionary(people.flatMap { person in person.emails.map { (Self.key($0), person) } }) { first, _ in first }
        if let visitor {
            if let known = person(with: visitor.email) { selection = known.id }
        } else if let selected { person.show(selected) } else { selection = (saved.first ?? collected.first)?.id }
    }

    // MARK: - Editing

    /// Without questions; the contact can be edited afterwards.
    func add(_ address: EmailAddress, to account: AccountID) {
        write { try await $0.addContact(name: address.name, emails: [address.email], account: account) }
    }

    /// - Parameter account: where the new contact is kept.
    func create(in account: AccountID, name: String = "", email: String = "") {
        form = ContactForm(contact: nil, account: account, name: name, emails: email)
    }

    func edit(_ person: AddressBookPerson) { form = ContactForm(editing: person.primary) }

    /// - Returns: false if the form has to be corrected first.
    @discardableResult
    func save(_ form: ContactForm) async -> Bool {
        var form = form
        form.problem = form.check()
        guard form.problem == nil else {
            self.form = form
            return false
        }
        do {
            if let contact = form.contact {
                try await store.updateContact(contact.id, name: form.name, emails: form.addresses.map(\.email), note: form.note)
            } else {
                query = ""
                selection = try await store.addContact(name: form.name, emails: form.addresses.map(\.email), note: form.note, account: form.account)
            }
            self.form = nil
            return true
        } catch {
            form.problem = ErrorText.describe(error)
            self.form = form
            return false
        }
    }

    /// Back to what the server has.
    func restore(_ contact: Contact) { write { try await $0.restoreContact(contact.id) } }
    func remove(_ contact: Contact) { write { try await $0.removeContact(contact.id) } }

    private func write(_ change: @escaping @Sendable (Store) async throws -> Void) {
        let store = self.store
        Task {
            do { try await change(store) } catch { problem = ErrorText.describe(error) }
        }
    }
}

/// What is typed about a contact.
struct ContactForm: Identifiable, Equatable {
    /// nil: a new one.
    let contact: Contact?
    let account: AccountID
    var name: String
    /// One address per line.
    var emails: String
    var note: String
    var problem: String?

    var id: ContactID? { contact?.id }

    init(contact: Contact?, account: AccountID, name: String, emails: String, note: String = "") {
        self.contact = contact; self.account = account; self.name = name; self.emails = emails; self.note = note
    }

    init(editing contact: Contact) {
        self.init(contact: contact, account: contact.accountID, name: contact.name ?? "", emails: contact.emails.joined(separator: "\n"), note: contact.note)
    }

    var addresses: [EmailAddress] {
        emails.split(whereSeparator: \.isNewline).flatMap { EmailAddress.parseList(String($0)) }
    }

    /// What is wrong, for the user.
    func check() -> String? {
        if let wrong = addresses.first(where: { !$0.isValid }) { return "“\(wrong.email)” isn’t a valid email address." }
        return addresses.isEmpty ? "Add an email address." : nil
    }
}
