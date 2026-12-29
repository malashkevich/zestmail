import Foundation

// What an account can tell about its owner and the people they know. All parts are capabilities of a connected account
// (`ConnectedAccount.identities`, `.profile`, `.contacts`): an account without them keeps working, the user fills them in by
// hand.

/// An address the owner may write from, as the server knows it.
public struct RemoteIdentity: Hashable, Sendable {
    public var email: String
    /// nil: the server gives no name for it, the name of the primary address is used.
    public var name: String?
    /// Where answers should go. nil: to the address itself.
    public var replyTo: String?
    /// The address new messages start with.
    public var isDefault: Bool
    /// The address of the account itself.
    public var isPrimary: Bool
    /// As the server has it, NOT sanitized. nil: no signature.
    public var signatureHTML: String?

    public init(email: String, name: String? = nil, replyTo: String? = nil, isDefault: Bool = false, isPrimary: Bool = false,
                signatureHTML: String? = nil) {
        self.email = email; self.name = name; self.replyTo = replyTo; self.isDefault = isDefault
        self.isPrimary = isPrimary; self.signatureHTML = signatureHTML
    }
}

/// The addresses of an account that are set up on the server. Read-only.
public protocol IdentityBackend: Sendable {
    /// Only those the server accepts in From.
    func listIdentities() async throws -> [RemoteIdentity]
}

/// The owner of an account, as the provider shows them.
public struct RemoteProfile: Hashable, Sendable {
    /// nil: the server did not say, which does not mean there is none.
    public var name: String?
    /// nil: the owner has not chosen a photo.
    public var photoURL: URL?
    public init(name: String? = nil, photoURL: URL? = nil) { self.name = name; self.photoURL = photoURL }
}

/// The owner's name and photo. Read-only.
public protocol ProfileBackend: Sendable {
    /// nil: the server does not tell, for example because the access was not granted. That is not an error.
    func profile() async throws -> RemoteProfile?
}

public struct RemoteContactID: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

/// The lists of an address book. Each is synchronized by itself.
public enum ContactList: String, Sendable, Codable, CaseIterable {
    /// The people the owner has saved.
    case saved
    /// The people the server remembers by itself because the owner wrote to them.
    case other
}

public struct RemoteContact: Hashable, Sendable {
    public var id: RemoteContactID
    public var name: String?
    /// The main address first.
    public var emails: [String]
    public init(id: RemoteContactID, name: String? = nil, emails: [String]) { self.id = id; self.name = name; self.emails = emails }
}

public struct ContactChanges: Sendable, Equatable {
    public var upserts: [RemoteContact]
    public var removals: [RemoteContactID]
    /// Pass to the next call. nil: the server gave none, the next call reads everything again.
    public var nextCursor: SyncCursor?
    /// The cursor is stale: nothing else in the answer is valid, call again without a cursor.
    public var resetRequired: Bool

    public init(upserts: [RemoteContact] = [], removals: [RemoteContactID] = [], nextCursor: SyncCursor? = nil, resetRequired: Bool = false) {
        self.upserts = upserts; self.removals = removals; self.nextCursor = nextCursor; self.resetRequired = resetRequired
    }
    public static let reset = ContactChanges(resetRequired: true)
}

/// The address book of an account. Read-only: edits stay on this Mac.
public protocol ContactsBackend: Sendable {
    /// Which lists the server has.
    var lists: [ContactList] { get }
    /// Everything (`cursor` is nil) or what has changed since the cursor was given.
    func changes(in list: ContactList, since cursor: SyncCursor?) async throws -> ContactChanges
}

public enum PeopleError: Error, Sendable, Equatable {
    /// The user signed in before the app asked for this access, or unticked it. Signing in again fixes it.
    case accessNotGranted
    /// The service is switched off for the app's project or for the user's organization. The text is the provider's.
    case serviceUnavailable(String)
}
