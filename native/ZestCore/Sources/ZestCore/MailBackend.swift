import Foundation

/// The boundary between the app and the mail provider. Everything provider-specific is behind it.
public protocol MailBackend: Sendable {
    var capabilities: BackendCapabilities { get }

    /// Containers with roles (inbox, sent, drafts, trash, archive, junk).
    func listMailboxes() async throws -> [RemoteMailbox]

    /// Changes of the scope since the cursor.
    ///
    /// - `cursor == nil`: return an empty batch with `nextCursor` = "now". It has no messages: the engine does
    ///   the first load through `page`, and everything that happens between getting the cursor and loading the
    ///   pages comes with the next call (applying it is idempotent).
    /// - `upserts`: the full header of a message. Its `mailboxes` is the complete set of containers of this
    ///   `id`; the engine replaces the previous set with it. `removals`: the message with this `id` is no
    ///   longer in the scope. In a backend with folders a move is the removal of the old `id` and the
    ///   appearance of a new one; the engine stitches them together by `rfcMessageID`.
    /// - `resetRequired`: the cursor is stale. The other fields of the batch are not used; the engine takes a
    ///   new cursor (`cursor == nil`) and reconciles what is loaded through `page`.
    /// - Scope: `.account` if `capabilities.syncScope == .account`, otherwise `.mailbox`.
    func changes(in scope: SyncScope, since cursor: SyncCursor?, limit: Int) async throws -> ChangeBatch

    /// A page of the container's headers, newest first. token == nil means the most recent ones.
    func page(of mailbox: RemoteMailboxID, before token: PageToken?, limit: Int) async throws -> HeaderPage

    /// The raw RFC 822 message.
    func fetchRaw(_ id: RemoteMessageID) async throws -> Data

    /// The same for a message nobody is waiting for yet. The engine asks for at most `capabilities.prefetchConcurrency`
    /// messages of each urgency at a time. The backend keeps such requests out of the way of `fetchRaw(_:)`: they must
    /// not use up the connection or the quota that an opened message needs. One where nothing is shared needs no
    /// implementation.
    func fetchRaw(_ id: RemoteMessageID, urgency: FetchUrgency) async throws -> Data

    /// A user action. Idempotent: a repeat after a dropped connection does not break the state. Messages no
    /// longer on the server are silently skipped. `archive`: labels remove Inbox; folders move to the folder
    /// with the archive role. `trash`: move to Trash (labels: only Trash remains). `move`: folders relocate;
    /// labels add the container and remove Inbox. `relabel`: exactly these containers are added and removed, whatever
    /// their role; empty lists do nothing. `deletePermanently`: the messages are gone from the server for good,
    /// whatever container they are in.
    func apply(_ mutation: Mutation) async throws

    /// Sends a finished message. Returns the `id` of the sent message on the server.
    ///
    /// - Recipients come from To, Cc and Bcc. The backend must remove Bcc from what the recipients see.
    /// - The backend puts a copy in Sent if the server does not do it itself. A copy that could not be saved is not
    ///   an error here; the engine follows up with `saveSentCopy`.
    /// - Sending is not idempotent, so an error must be honest about the outcome: `.offline`, `.rateLimited`,
    ///   `.authenticationRequired`, `.notFound`, 4xx statuses and `NotSentError` mean the message definitely was
    ///   NOT sent; anything else means unknown. What the engine does then depends on `capabilities.confirmsUnsent`.
    func send(_ rfc822: Data, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID

    /// Find a sent message by `Message-ID` (without angle brackets). nil means it is not among the sent ones.
    /// This is how the engine finds out what happened to a message when the response to `send` was lost. The
    /// server may have replaced `Message-ID` with its own, so the backend also checks the copy in the
    /// `OutgoingHeader.id` header.
    func findSent(rfcMessageID: String) async throws -> RemoteMessageID?

    /// Makes sure that Sent has a copy of a message that went out through `send`, or that the user says went out.
    ///
    /// - A backend whose server does this itself (`capabilities.keepsSentCopy`) needs no implementation: the default
    ///   does nothing.
    /// - Idempotent: if the copy is already in Sent, does nothing. Throws if the copy could not be saved; the engine
    ///   then keeps the message and calls again.
    func saveSentCopy(_ rfc822: Data) async throws

    /// Write a draft. `replacing` is the previous version; the `id` after writing is new.
    /// - Parameter thread: the thread of a new reply draft.
    func saveDraft(_ rfc822: Data, replacing: RemoteMessageID?, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID

    /// Delete the draft for good (it was sent or discarded). A draft that is already gone is not an error.
    func deleteDraft(_ id: RemoteMessageID) async throws

    /// Server search: only ids, newest first. Most of the found messages are usually already in the database
    /// and headers are expensive, so the engine fetches the missing ones separately through `fetchHeaders`.
    /// Without a container it searches everywhere except Trash and Junk. The result can be wider than the query
    /// (an address inside another address): the caller does the exact check.
    func search(_ query: RemoteQuery, page: PageToken?) async throws -> SearchPage

    /// Message headers by id, in the same order. Messages that no longer exist are skipped.
    func fetchHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteHeader]

    /// What the headers of these messages say about mailing lists, without their bodies. For messages that came before
    /// `RemoteHeader.list` was read; the engine calls it in the background, with at most `capabilities.listHeaderBatch` ids
    /// at a time. Messages that no longer exist are missing from the result.
    func fetchListHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteMessageID: ListHeaders]

    /// Every message of a server thread, wherever it is: only ids, in any order. The engine asks only a backend with
    /// `capabilities.serverThreads`. A thread that is gone is `.notFound`.
    func messages(inThread thread: RemoteThreadID) async throws -> [RemoteMessageID]

    // Containers made by the user. Only with `capabilities.managesMailboxes`. System containers are refused with a 4xx
    // status, and so is a name that is taken or that the server cannot have.

    /// A new container. Nested ones exist where the server has them; `name` is one name, not a path.
    func createMailbox(named name: String, in parent: RemoteMailboxID?) async throws -> RemoteMailboxID
    /// Changes the name in place; what is nested goes along. With folders the `id` of the container, of the nested ones
    /// and of every message in them may change; `changes` does not tell about it.
    /// - Returns: the containers whose `id` has changed, old to new. Empty if the ids are the same.
    @discardableResult
    func renameMailbox(_ id: RemoteMailboxID, named name: String) async throws -> [RemoteMailboxID: RemoteMailboxID]
    /// Deletes the container with the nested ones. What happens to the messages: `keepsMailOfDeletedMailbox`.
    /// One that is already gone is not an error.
    func deleteMailbox(_ id: RemoteMailboxID) async throws
    /// "Something changed" signals. IDLE, polling or push is the backend's business. Every call returns a new
    /// independent stream; it lives while it is read and finishes on cancellation.
    func events() -> AsyncStream<BackendEvent>
}

extension MailBackend {
    /// A draft outside any thread.
    public func saveDraft(_ rfc822: Data, replacing: RemoteMessageID?) async throws -> RemoteMessageID {
        try await saveDraft(rfc822, replacing: replacing, replyingTo: nil)
    }

    public func saveSentCopy(_ rfc822: Data) async throws {}

    public func fetchRaw(_ id: RemoteMessageID, urgency: FetchUrgency) async throws -> Data { try await fetchRaw(id) }

    public func messages(inThread thread: RemoteThreadID) async throws -> [RemoteMessageID] { [] }
    public func createMailbox(named name: String, in parent: RemoteMailboxID?) async throws -> RemoteMailboxID {
        throw BackendError.notImplemented("createMailbox")
    }
    @discardableResult
    public func renameMailbox(_ id: RemoteMailboxID, named name: String) async throws -> [RemoteMailboxID: RemoteMailboxID] {
        throw BackendError.notImplemented("renameMailbox")
    }
    public func deleteMailbox(_ id: RemoteMailboxID) async throws { throw BackendError.notImplemented("deleteMailbox") }

    /// For a backend where a whole header costs the same.
    public func fetchListHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteMessageID: ListHeaders] {
        let headers = try await fetchHeaders(ids)
        return Dictionary(headers.compactMap { header in header.list.map { (header.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }
}

/// Why a message is downloaded before the user has opened it.
public enum FetchUrgency: Sendable {
    /// It is next to the open one in the list: likely to be opened in a moment.
    case nearby
    /// It may be opened some day.
    case ahead
}

/// Service headers of outgoing messages.
public enum OutgoingHeader {
    /// A copy of our `Message-ID`: the server may replace `Message-ID` but does not touch this header.
    public static let id = "X-ZestMail-ID"
}

public struct BackendCapabilities: Sendable, Equatable {
    public var containerKind: ContainerKind
    /// The server groups messages into threads itself.
    public var serverThreads: Bool
    public var syncScope: SyncScopeKind
    /// The server puts a copy in Sent itself.
    public var keepsSentCopy: Bool
    /// The user can put several labels on a message.
    public var customLabels: Bool
    /// `findSent` returning nil proves that the message was not sent. false: a message can be accepted and leave
    /// nothing to find, so after an unknown outcome the engine never sends it again by itself.
    public var confirmsUnsent: Bool
    /// The server can delete messages for good, bypassing or emptying Trash. false: `Mutation.deletePermanently` is
    /// refused, and the server empties Trash and Junk in its own time.
    public var deletesPermanently: Bool
    /// `search` checks the names of attachments. false: only the messages whose bodies are on this Mac can be found by them.
    public var searchesFilenames: Bool
    /// The user can create, rename and delete containers.
    public var managesMailboxes: Bool
    /// Deleting a container leaves its messages in the account (in All Mail). false: they are deleted with it.
    public var keepsMailOfDeletedMailbox: Bool
    /// How many messages `fetchListHeaders` may be asked about in one background portion. 0: the backend does not tell mailing
    /// lists apart, and only the messages whose bodies are on this Mac are known to come from one.
    public var listHeaderBatch: Int
    /// How many messages to download at a time before the user opens them.
    public var prefetchConcurrency: Int

    /// - Parameters:
    ///   - confirmsUnsent: nil means the same as `keepsSentCopy`.
    ///   - keepsMailOfDeletedMailbox: nil means as usual for the kind: labels keep the messages, folders do not.
    public init(containerKind: ContainerKind, serverThreads: Bool, syncScope: SyncScopeKind,
                keepsSentCopy: Bool, customLabels: Bool, confirmsUnsent: Bool? = nil,
                deletesPermanently: Bool = false, searchesFilenames: Bool = false,
                managesMailboxes: Bool = false, keepsMailOfDeletedMailbox: Bool? = nil,
                listHeaderBatch: Int = 0, prefetchConcurrency: Int = 1) {
        self.containerKind = containerKind; self.serverThreads = serverThreads
        self.syncScope = syncScope; self.keepsSentCopy = keepsSentCopy; self.customLabels = customLabels
        self.confirmsUnsent = confirmsUnsent ?? keepsSentCopy
        self.deletesPermanently = deletesPermanently; self.searchesFilenames = searchesFilenames
        self.managesMailboxes = managesMailboxes
        self.keepsMailOfDeletedMailbox = keepsMailOfDeletedMailbox ?? (containerKind == .labels)
        self.listHeaderBatch = listHeaderBatch
        self.prefetchConcurrency = prefetchConcurrency
    }
}

public enum SyncScopeKind: String, Sendable, Codable { case account, mailbox }

public enum SyncScope: Hashable, Sendable {
    case account
    case mailbox(RemoteMailboxID)
}

public struct ChangeBatch: Sendable {
    /// New and changed messages: headers, flags, containers.
    public var upserts: [RemoteHeader]
    public var removals: [RemoteMessageID]
    public var nextCursor: SyncCursor
    public var hasMore: Bool
    /// The cursor is stale, the scope has to be rebuilt.
    public var resetRequired: Bool

    public init(upserts: [RemoteHeader] = [], removals: [RemoteMessageID] = [], nextCursor: SyncCursor,
                hasMore: Bool = false, resetRequired: Bool = false) {
        self.upserts = upserts; self.removals = removals; self.nextCursor = nextCursor
        self.hasMore = hasMore; self.resetRequired = resetRequired
    }
}

public enum Mutation: Sendable, Equatable {
    case setRead([RemoteMessageID], Bool)
    case setFlagged([RemoteMessageID], Bool)
    case archive([RemoteMessageID])
    case trash([RemoteMessageID])
    case move([RemoteMessageID], to: RemoteMailboxID)
    /// Only with `customLabels`.
    case addToMailbox([RemoteMessageID], RemoteMailboxID)
    case removeFromMailbox([RemoteMessageID], RemoteMailboxID)
    /// Several labels at once, in one step. Only with `customLabels`.
    case relabel([RemoteMessageID], add: [RemoteMailboxID], remove: [RemoteMailboxID])
    /// Only with `deletesPermanently`. Cannot be undone.
    case deletePermanently([RemoteMessageID])
}

/// A structured server search query; the backend translates it into its own syntax.
public struct RemoteQuery: Sendable, Equatable {
    public struct Participant: Sendable, Hashable {
        public var email: String
        public var role: ParticipantRole
        public init(email: String, role: ParticipantRole = .with) { self.email = email; self.role = role }
    }

    /// Every word must occur somewhere in the message; phrases are in double quotes.
    public var text: String
    public var participant: Participant?
    /// nil means the whole account without Trash and Junk, unless `mailboxes` names some.
    public var mailbox: RemoteMailboxID?
    /// A backend leaves out what its server cannot check: the result may be wider than the query, not narrower.
    public var conditions: [SearchCondition]
    /// The message must be in each of them. Unlike `mailbox`, that is a condition: with it alone, everything there is found.
    public var mailboxes: [RemoteMailboxID]
    public var excludedMailboxes: [RemoteMailboxID]
    public init(text: String, participant: Participant? = nil, mailbox: RemoteMailboxID? = nil, conditions: [SearchCondition] = [],
                mailboxes: [RemoteMailboxID] = [], excludedMailboxes: [RemoteMailboxID] = []) {
        self.text = text; self.participant = participant; self.mailbox = mailbox; self.conditions = conditions
        self.mailboxes = mailboxes; self.excludedMailboxes = excludedMailboxes
    }

    /// Where to look: `mailbox` and `mailboxes` together, without repetitions.
    public var places: [RemoteMailboxID] {
        ([mailbox].compactMap { $0 } + mailboxes).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}

/// A person's role in the message. `with` means any of the three.
public enum ParticipantRole: String, Sendable, Codable, CaseIterable {
    case with, from, to, cc
}

public struct SearchPage: Sendable, Equatable {
    public var ids: [RemoteMessageID]
    /// nil means nothing more was found.
    public var nextToken: PageToken?
    public init(ids: [RemoteMessageID], nextToken: PageToken? = nil) { self.ids = ids; self.nextToken = nextToken }
}

public enum BackendEvent: Sendable, Equatable {
    /// Something changed in the scope; the engine requests `changes`.
    case changed(SyncScope)
}

public enum BackendError: Error, Sendable, Equatable {
    /// This backend does not implement the method yet (stage 0).
    case notImplemented(String)
    /// A new sign-in is needed: the token was revoked or expired and cannot be refreshed.
    case authenticationRequired
    case notFound
    /// No network or the server is unavailable; can be retried.
    case offline
    case rateLimited(retryAfter: TimeInterval?)
    case server(status: Int, message: String)
}

/// Thrown by `send` when something is wrong with the server but the message definitely was not sent, for example no
/// secure connection. Can be retried a limited number of times.
public struct NotSentError: LocalizedError, Sendable, Equatable {
    /// For display.
    public var message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - Connecting an account

/// An account ready for work: the address and the backend behind it.
public struct ConnectedAccount: Sendable {
    /// The value of `account.kind` in the database: "gmail", "imap", "fake-labels"…
    public var kind: String
    public var email: String
    public var backend: any MailBackend
    /// The calendars of the same account. nil: this kind of account has none.
    public var calendar: (any CalendarBackend)?
    /// The addresses the server lets the owner write from. nil: the server does not tell, the user adds them by hand.
    public var identities: (any IdentityBackend)?
    /// The name and the photo of the owner. nil: the server does not tell, the user types the name.
    public var profile: (any ProfileBackend)?
    /// The address book of the same account. nil: this kind of account has none, only contacts kept on this Mac.
    public var contacts: (any ContactsBackend)?
    /// Blocking senders on the server. nil: the server cannot do it, blocked mail is moved while the app is running.
    public var filters: (any FilterBackend)?
    public init(kind: String, email: String, backend: any MailBackend, calendar: (any CalendarBackend)? = nil,
                identities: (any IdentityBackend)? = nil, profile: (any ProfileBackend)? = nil, contacts: (any ContactsBackend)? = nil,
                filters: (any FilterBackend)? = nil) {
        self.kind = kind; self.email = email; self.backend = backend; self.calendar = calendar
        self.identities = identities; self.profile = profile; self.contacts = contacts; self.filters = filters
    }
}

/// The saved sessions of one kind of mailbox; there can be several mailboxes of a kind. The interface knows only
/// these protocols; the app's composition root supplies the implementations. How a new mailbox is added depends on
/// the kind, see `BrowserSignInConnector`.
public protocol AccountConnector: Sendable {
    /// The value of `account.kind` this connector serves.
    var kind: String { get }
    /// All saved sessions of this connector. Does not touch the network.
    func restore() async -> [ConnectedAccount]
    /// Forgets one mailbox: deletes its saved credentials and revokes them where possible. The other mailboxes
    /// stay connected.
    func signOut(email: String) async
}

/// A connector whose sign-in happens in the browser (OAuth).
public protocol BrowserSignInConnector: AccountConnector {
    /// Signs in to one more mailbox. Signing in to an already connected address replaces its tokens. Throws
    /// `CancellationError` if the user cancelled. A cancelled sign-in, or one that a later sign-in of the same
    /// connector superseded, leaves no saved credentials.
    func signIn() async throws -> ConnectedAccount

    /// The same when it is known which mailbox should be signed in to, for example again.
    /// - Parameter email: only a hint: the user can still choose another mailbox, so compare the address of the
    ///   result. nil is the same as `signIn()`.
    func signIn(expecting email: String?) async throws -> ConnectedAccount
}

extension BrowserSignInConnector {
    /// For connectors that cannot use the hint.
    public func signIn(expecting email: String?) async throws -> ConnectedAccount { try await signIn() }
}
