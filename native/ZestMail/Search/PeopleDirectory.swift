import ZestCore
import ZestSearch
import ZestStore
import Foundation

/// People from the correspondence and the contacts for suggestions in search and in message addresses. One copy per mailbox, in
/// memory.
///
/// A summary over the whole mailbox takes fractions of a second, so it is recomputed in the background when new
/// messages appear, not on every keystroke.
@MainActor
final class PeopleDirectory {
    private(set) var people: [MailPerson] = []
    /// The directory has been updated.
    var onChange: () -> Void = {}

    private let store: Store
    private let account: AccountID
    private let owner: String
    private var tasks: [Task<Void, Never>] = []
    private var rebuilding: Task<Void, Never>?
    private var isStale = false

    /// Messages of the first synchronization come in batches: no need to recompute for each.
    private static let pause = Duration.seconds(3)

    init(store: Store, account: AccountID, owner: String) {
        self.store = store; self.account = account; self.owner = owner
    }

    func start() {
        guard tasks.isEmpty else { return }
        let store = self.store, account = self.account
        tasks = [
            Task { [weak self] in
                do { for try await _ in store.newestMessage(of: account).values { self?.rebuild() } } catch {}
            },
            Task { [weak self] in
                do { for try await _ in store.contacts().values { self?.rebuild() } } catch {}
            },
        ]
    }

    /// One at a time, with a pause after each; whatever changes meanwhile is one more.
    private func rebuild() {
        isStale = true
        guard rebuilding == nil, !tasks.isEmpty else { return }
        let store = self.store, account = self.account, owner = self.owner
        rebuilding = Task { [weak self] in
            while let self, self.isStale, !Task.isCancelled {
                self.isStale = false
                if let people = try? await Self.build(store: store, account: account, owner: owner), !Task.isCancelled {
                    self.people = people
                    self.onChange()
                }
                try? await Task.sleep(for: Self.pause)
            }
            self?.rebuilding = nil
        }
    }

    func cancel() {
        for task in tasks { task.cancel() }
        tasks = []
        rebuilding?.cancel()
    }

    /// Address suggestions in the compose window.
    func suggest(_ text: String) -> [EmailAddress] { suggestMailPeople(people, query: text) }

    @concurrent
    private nonisolated static func build(store: Store, account: AccountID, owner: String) async throws -> [MailPerson] {
        // The people of one mailbox are not suggested in another: a server's contacts belong to its mailbox. The ones added by
        // hand belong to no server and are for all mailboxes.
        let contacts = try await store.contacts().fetch().filter { $0.accountID == account || $0.kind == .local }.map { SavedContact(name: $0.name ?? "", emails: $0.emails, isCollected: !$0.isSaved) }
        return buildMailPeople(contacts: contacts, correspondents: try await store.correspondents(of: account).fetch(), owner: owner)
    }
}
