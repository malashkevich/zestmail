import Foundation
import ZestCore
import ZestImap

/// What to show while a mailbox of one kind is being added. The composition root supplies the texts, the screens do
/// not know about the provider.
struct SignInPresentation: Sendable {
    /// The label of the sign-in button.
    var buttonTitle: String
    /// The hint shown while signing in.
    var progressMessage: String
    /// Why sign-in is impossible (for example, no OAuth client is configured). nil means everything is ready.
    var setupProblem: String?
}

/// A connector whose mailboxes open with an address, a password and server settings. `ImapConnector` in the app, a demo
/// one with `-fake`.
protocol PasswordSignInConnector: AccountConnector {
    /// Finds the servers for the address. nil: not found, the user has to enter them.
    func discover(email: String) async -> ImapServerSettings?
    /// The servers a mailbox was connected with, for signing in to it again.
    func savedSettings(email: String) async -> ImapServerSettings?
    /// Checks the password and saves the mailbox. Signing in to a connected address replaces its password and settings.
    func signIn(email: String, password: String, settings: ImapServerSettings) async throws -> ConnectedAccount
}

extension ImapConnector: PasswordSignInConnector {}

/// One kind of mailbox the app can add, with everything the interface needs to offer it.
struct AccountProvider: Identifiable {
    /// How the user proves that the mailbox is theirs.
    enum SignIn {
        /// On the provider's page in the browser.
        case browser(any BrowserSignInConnector)
        /// With an address, a password and server settings, in the app's own form.
        case credentials(any PasswordSignInConnector)
    }

    /// The name in the list of providers.
    var title: String
    /// Tells mailboxes with the same address apart.
    var shortName: String
    /// A line under the name.
    var detail: String?
    var systemImage: String
    var presentation: SignInPresentation
    var signIn: SignIn
    /// What mailboxes of this kind can do. Needed for a mailbox that is in the database while its credentials are
    /// gone: there is no backend to ask.
    var capabilities: BackendCapabilities

    var connector: any AccountConnector {
        switch signIn {
        case let .browser(connector): connector
        case let .credentials(connector): connector
        }
    }

    /// The value of `account.kind` in the database.
    var kind: String { connector.kind }
    var id: String { kind }
}

/// Stands in for the server of a mailbox whose credentials are gone: the mail in the database stays readable, and
/// every request answers "sign in again". Actions wait in the queue until then.
struct SignedOutBackend: MailBackend {
    let capabilities: BackendCapabilities

    func listMailboxes() async throws -> [RemoteMailbox] { throw BackendError.authenticationRequired }
    func changes(in scope: SyncScope, since cursor: SyncCursor?, limit: Int) async throws -> ChangeBatch { throw BackendError.authenticationRequired }
    func page(of mailbox: RemoteMailboxID, before token: PageToken?, limit: Int) async throws -> HeaderPage { throw BackendError.authenticationRequired }
    func fetchRaw(_ id: RemoteMessageID) async throws -> Data { throw BackendError.authenticationRequired }
    func apply(_ mutation: Mutation) async throws { throw BackendError.authenticationRequired }
    func send(_ rfc822: Data, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID { throw BackendError.authenticationRequired }
    // Without this the protocol's default would claim that the copy is saved.
    func saveSentCopy(_ rfc822: Data) async throws { throw BackendError.authenticationRequired }
    func findSent(rfcMessageID: String) async throws -> RemoteMessageID? { throw BackendError.authenticationRequired }
    func saveDraft(_ rfc822: Data, replacing: RemoteMessageID?, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        throw BackendError.authenticationRequired
    }
    func deleteDraft(_ id: RemoteMessageID) async throws { throw BackendError.authenticationRequired }
    func search(_ query: RemoteQuery, page: PageToken?) async throws -> SearchPage { throw BackendError.authenticationRequired }
    func fetchHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteHeader] { throw BackendError.authenticationRequired }
    func events() -> AsyncStream<BackendEvent> { AsyncStream { $0.finish() } }
}
