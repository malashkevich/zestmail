import Foundation

/// Sign-in without a network: returns FakeBackend. Used in tests and when the app is launched with `-fake`.
/// Holds one or several demo mailboxes, each with its own address, messages and backend.
public actor FakeConnector: BrowserSignInConnector {
    /// A demo mailbox. It exists, like a mailbox on a server, whether or not it is connected.
    public struct Mailbox: Sendable {
        public let email: String
        public let backend: FakeBackend
        public let calendar: FakeCalendarBackend
        /// Only a labels mailbox has these, like the servers it imitates: with folders the user adds addresses and
        /// contacts by hand.
        public let identities: FakeIdentityBackend?
        public let profile: FakeProfileBackend?
        public let contacts: FakeContactsBackend?
        /// The same with blocking on the server.
        public let filters: FakeFilterBackend?
    }

    public nonisolated let kind: String
    /// All demo mailboxes, in the order in which `signIn()` connects them.
    public nonisolated let mailboxes: [Mailbox]
    /// Lowercased addresses.
    private var connected: Set<String>
    private var signInDelay: Duration
    private var signInError: (any Error)?

    /// - Parameters:
    ///   - datasets: one per mailbox, at least one; the owner addresses must differ.
    ///   - connected: how many of the first mailboxes have a "saved session" at launch (then `restore()` returns
    ///     them at once).
    ///   - signInDelay: how long the "browser sign-in" takes.
    public init(mode: ContainerKind, datasets: [FakeDataset], backendDelay: Duration = .zero,
                connected: Int = 1, signInDelay: Duration = .milliseconds(800)) {
        precondition(!datasets.isEmpty, "FakeConnector needs at least one mailbox")
        precondition(Set(datasets.map { $0.owner.email.lowercased() }).count == datasets.count, "Mailbox addresses must differ")
        kind = mode == .labels ? "fake-labels" : "fake-folders"
        mailboxes = datasets.enumerated().map { index, dataset in
            Mailbox(email: dataset.owner.email, backend: FakeBackend(mode: mode, dataset: dataset, delay: backendDelay,
                                                                          // With labels the demo stands for Gmail, which does not delete permanently.
                                                                          deletesPermanently: mode == .folders),
                    calendar: .demo(owner: dataset.owner, delay: backendDelay),
                    identities: mode == .labels ? .demo(owner: dataset.owner) : nil,
                    // One with a photo and one without.
                    profile: mode == .labels ? .demo(owner: dataset.owner, hasPhoto: index == 0) : nil,
                    contacts: mode == .labels ? (index == 0 ? .demo() : .demoPersonal()) : nil,
                    filters: mode == .labels ? FakeFilterBackend() : nil)
        }
        self.connected = Set(datasets.prefix(max(0, connected)).map { $0.owner.email.lowercased() })
        self.signInDelay = signInDelay
    }

    /// A single mailbox.
    /// - Parameter signedIn: whether there is a "saved session" at launch.
    public init(mode: ContainerKind, dataset: FakeDataset = .sample(), backendDelay: Duration = .zero,
                signedIn: Bool = true, signInDelay: Duration = .milliseconds(800)) {
        self.init(mode: mode, datasets: [dataset], backendDelay: backendDelay, connected: signedIn ? 1 : 0,
                  signInDelay: signInDelay)
    }

    /// The first mailbox.
    public nonisolated var backend: FakeBackend { mailboxes[0].backend }
    public nonisolated var email: String { mailboxes[0].email }

    /// The backend of the mailbox with this address, connected or not.
    public nonisolated func backend(for email: String) -> FakeBackend? {
        mailboxes.first { $0.email.lowercased() == email.lowercased() }?.backend
    }

    /// The next `signIn()` fails with this error (once).
    public func failNextSignIn(with error: any Error) { signInError = error }

    public func restore() async -> [ConnectedAccount] {
        mailboxes.filter(isConnected).map(account(for:))
    }

    /// Connects the first mailbox that is not connected yet. If all are, signs in to the first one again.
    public func signIn() async throws -> ConnectedAccount { try await signIn(expecting: nil) }

    /// Connects the demo mailbox with this address; without one, the same as `signIn()`.
    public func signIn(expecting email: String?) async throws -> ConnectedAccount {
        if signInDelay > .zero { try await Task.sleep(for: signInDelay) }
        try Task.checkCancellation()
        if let error = signInError {
            signInError = nil
            throw error
        }
        let expected = mailboxes.first { $0.email.lowercased() == email?.lowercased() }
        let mailbox = expected ?? mailboxes.first { !isConnected($0) } ?? mailboxes[0]
        connected.insert(mailbox.email.lowercased())
        return account(for: mailbox)
    }

    public func signOut(email: String) async { connected.remove(email.lowercased()) }

    private func isConnected(_ mailbox: Mailbox) -> Bool { connected.contains(mailbox.email.lowercased()) }

    private func account(for mailbox: Mailbox) -> ConnectedAccount {
        ConnectedAccount(kind: kind, email: mailbox.email, backend: mailbox.backend, calendar: mailbox.calendar,
                         identities: mailbox.identities, profile: mailbox.profile, contacts: mailbox.contacts, filters: mailbox.filters)
    }
}
