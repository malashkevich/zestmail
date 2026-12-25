import Foundation
import Observation
import ZestCore
import ZestStore

/// A person by their addresses: what the address book knows, the mail, files and meetings shared with them, and the user's
/// note. From the database only. Whoever shows a person creates one of these and tells it whom to show.
@Observable @MainActor
final class PersonModel {
    /// nil: nobody is shown.
    private(set) var emails: [String] = []
    /// What the address book has. nil: nothing, the person is known from mail only.
    private(set) var contact: AddressBookPerson?
    /// Newest first, from all mailboxes. Here and below nil: not read yet.
    private(set) var conversations: [PersonConversation]?
    private(set) var summary: PersonSummary?
    private(set) var files: PersonFiles?
    private(set) var meetings: PersonMeetings?
    /// For a person who is not a contact, a contact has a note of its own.
    private var looseNote: String?

    /// The name the message calls them by.
    private var mailName: String?
    @ObservationIgnored let store: Store
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    /// Notes go to the database in the order they were typed.
    @ObservationIgnored private var lastWrite: Task<Void, Never>?

    init(store: Store) { self.store = store }

    var name: String { address?.displayName ?? "" }
    var address: EmailAddress? { emails.first.map { EmailAddress(name: contact?.name ?? mailName, email: $0) } }
    var note: String? { contact.map(\.note).flatMap { $0.isEmpty ? nil : $0 } ?? looseNote }

    func show(_ person: AddressBookPerson?) { show(emails: person?.emails ?? [], contact: person) }

    /// - Parameter contact: the address book's idea of the address; it may know others of the same person.
    func show(_ address: EmailAddress?, contact: AddressBookPerson?) {
        show(emails: contact?.emails ?? address.map { [$0.email] } ?? [], contact: contact, name: address?.name)
    }

    func show(emails: [String], contact: AddressBookPerson? = nil, name: String? = nil) {
        if contact != self.contact { self.contact = contact }
        if name != mailName { mailName = name }
        guard emails != self.emails else { return }
        self.emails = emails
        for task in tasks { task.cancel() }
        tasks = []
        (conversations, summary, files, meetings, looseNote) = (nil, nil, nil, nil, nil)
        guard !emails.isEmpty else { return }
        observe(store.conversations(with: emails), \.conversations)
        observe(store.summary(ofPerson: emails), \.summary)
        observe(store.files(withPerson: emails), \.files)
        observe(store.meetings(withPerson: emails), \.meetings)
        observe(store.note(aboutPerson: emails), \.looseNote)
    }

    private func observe<Value: Equatable & Sendable>(_ query: StoreQuery<Value>, _ path: ReferenceWritableKeyPath<PersonModel, Value?>) {
        tasks.append(Task { [weak self] in
            do {
                for try await value in query.values {
                    guard let self, !Task.isCancelled else { return }
                    if self[keyPath: path] != value { self[keyPath: path] = value }
                }
            } catch {}
        })
    }

    /// - Parameter emails: whose note it is: another person may be shown by the time it is saved.
    func saveNote(_ text: String, of emails: [String], contact: Contact?) {
        let store = self.store, previous = lastWrite
        lastWrite = Task {
            await previous?.value
            if let contact {
                try? await store.updateContact(contact.id, name: contact.name, emails: contact.emails, note: text)
                // One written before they became a contact would come back when this one is emptied.
                try? await store.setNote("", aboutPerson: emails)
            } else {
                try? await store.setNote(text, aboutPerson: emails)
            }
        }
    }

    func finishWriting() async { await lastWrite?.value }
}
