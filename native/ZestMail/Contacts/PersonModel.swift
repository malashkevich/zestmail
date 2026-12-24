import Observation
import ZestCore
import ZestStore

/// A person by their addresses: what the address book knows and the latest conversations, from the database only. Whoever
/// shows a person creates one of these and tells it whom to show.
@Observable @MainActor
final class PersonModel {
    /// nil: nobody is shown.
    private(set) var emails: [String] = []
    /// What the address book has. nil: nothing, the person is known from mail only.
    private(set) var contact: AddressBookPerson?
    /// Newest first, from all mailboxes. nil: not read yet.
    private(set) var conversations: [PersonConversation]?

    @ObservationIgnored private let store: Store
    @ObservationIgnored private var task: Task<Void, Never>?

    init(store: Store) { self.store = store }

    var name: String { contact?.displayName ?? emails.first ?? "" }
    var address: EmailAddress? { emails.first.map { EmailAddress(name: contact?.name, email: $0) } }

    func show(_ person: AddressBookPerson?) { show(emails: person?.emails ?? [], contact: person) }

    func show(emails: [String], contact: AddressBookPerson? = nil) {
        self.contact = contact
        guard emails != self.emails else { return }
        self.emails = emails
        conversations = emails.isEmpty ? [] : nil
        task?.cancel()
        guard !emails.isEmpty else { return }
        let store = self.store
        task = Task { [weak self] in
            do {
                for try await found in store.conversations(with: emails).values {
                    guard let self, !Task.isCancelled else { return }
                    self.conversations = found
                }
            } catch {}
        }
    }
}
