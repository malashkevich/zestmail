import ZestCore
import Foundation
import Observation

/// Adding a mailbox or signing in to one again: the chosen provider, the attempt in progress, its error. The
/// sign-in screen (no mailboxes yet) and the sheet over the main window show the same one.
@Observable @MainActor
final class AccountSignIn {
    let providers: [AccountProvider]
    /// nil: the user has yet to choose.
    private(set) var provider: AccountProvider?
    private(set) var isWorking = false
    private(set) var error: String?
    /// The page that helps with `error`.
    private(set) var helpLink: ErrorText.HelpLink?
    /// What is typed in, if the provider asks for a password. Lives as long as the provider is chosen.
    private(set) var form: PasswordSignInForm?
    /// The mailbox being signed in to again. nil means a new one is being added.
    private(set) var expectedEmail: String?

    /// Opens the mailbox. An error is shown to the user.
    @ObservationIgnored var accept: (ConnectedAccount) async throws -> Void = { _ in }
    /// Sign-in succeeded after the user had cancelled it.
    @ObservationIgnored var discard: (ConnectedAccount) async -> Void = { _ in }

    @ObservationIgnored private var task: Task<Void, Never>?
    /// The number of the attempt: the response of a cancelled attempt is ignored.
    @ObservationIgnored private var attempt = 0
    /// Mailboxes whose sign-in succeeded after another attempt had started.
    @ObservationIgnored private var leftovers: [ConnectedAccount] = []

    init(providers: [AccountProvider]) { self.providers = providers }

    /// Cancels the attempt in progress and starts over.
    /// - Parameter email: the mailbox to sign in to again.
    func reset(expecting email: String? = nil) {
        task?.cancel()
        task = nil
        attempt += 1
        provider = nil
        form?.cancelLookup()
        form = nil
        isWorking = false
        error = nil
        helpLink = nil
        expectedEmail = email
        discardLeftovers()
    }

    /// A newer attempt may be signing in to the same mailbox, so its end comes first. `discard` leaves the credentials
    /// of open mailboxes alone.
    private func discardLeftovers() {
        guard !isWorking, !leftovers.isEmpty else { return }
        let accounts = leftovers
        leftovers = []
        Task { for account in accounts { await discard(account) } }
    }

    /// The browser opens at once; other ways of signing in first ask for what they need.
    func choose(_ provider: AccountProvider) {
        self.provider = provider
        error = nil
        helpLink = nil
        guard provider.presentation.setupProblem == nil else { return }
        switch provider.signIn {
        case let .browser(connector): run { [expectedEmail] in try await connector.signIn(expecting: expectedEmail) }
        case let .credentials(connector): form = PasswordSignInForm(connector: connector, signingInAgainTo: expectedEmail)
        }
    }

    /// Stops the attempt in progress; what has been typed stays.
    func stop() {
        task?.cancel()
        task = nil
        attempt += 1
        isWorking = false
        discardLeftovers()
    }

    func retry() {
        if let provider { choose(provider) }
    }

    /// What was wrong no longer applies: another address is being typed.
    func dismissError() {
        error = nil
        helpLink = nil
    }

    /// Runs one attempt, whatever the way of signing in: a form calls this with its own request.
    func run(_ signIn: @escaping () async throws -> ConnectedAccount) {
        task?.cancel()
        attempt += 1
        let current = attempt
        error = nil
        helpLink = nil
        isWorking = true
        task = Task {
            do {
                let account = try await signIn()
                guard current == attempt else {
                    leftovers.append(account)
                    return discardLeftovers()
                }
                try await accept(account)
                if current == attempt { reset() }
            } catch {
                guard current == attempt else { return }
                isWorking = false
                if !(error is CancellationError) {
                    self.error = ErrorText.describe(error)
                    helpLink = ErrorText.helpLink(for: error)
                }
                discardLeftovers()
            }
        }
    }
}
