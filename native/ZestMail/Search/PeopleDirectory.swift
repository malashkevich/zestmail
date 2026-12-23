import ZestCore
import ZestSearch
import ZestStore
import Foundation

/// People from the correspondence for suggestions in search and in message addresses. One copy per mailbox, in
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
    private var task: Task<Void, Never>?

    /// Messages of the first synchronization come in batches: no need to recompute for each.
    private static let pause = Duration.seconds(3)

    init(store: Store, account: AccountID, owner: String) {
        self.store = store; self.account = account; self.owner = owner
    }

    func start() {
        guard task == nil else { return }
        let store = self.store, account = self.account, owner = self.owner
        task = Task { [weak self] in
            do {
                // During the recomputation and the pause, the observation skips intermediate values.
                for try await _ in store.newestMessage(of: account).values {
                    let people = try await Self.build(store: store, account: account, owner: owner)
                    guard let self, !Task.isCancelled else { return }
                    self.people = people
                    self.onChange()
                    try await Task.sleep(for: Self.pause)
                }
            } catch {}
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    /// Address suggestions in the compose window.
    func suggest(_ text: String) -> [EmailAddress] { suggestMailPeople(people, query: text) }

    @concurrent
    private nonisolated static func build(store: Store, account: AccountID, owner: String) async throws -> [MailPerson] {
        buildMailPeople(correspondents: try await store.correspondents(of: account).fetch(), owner: owner)
    }
}
