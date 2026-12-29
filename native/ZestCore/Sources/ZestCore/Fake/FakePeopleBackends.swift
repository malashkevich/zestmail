import Foundation

/// Addresses "set up on the server", in memory.
public actor FakeIdentityBackend: IdentityBackend {
    private var identities: [RemoteIdentity]
    private var failure: (any Error)?
    public private(set) var requests = 0

    public init(_ identities: [RemoteIdentity]) { self.identities = identities }

    public func listIdentities() async throws -> [RemoteIdentity] {
        requests += 1
        if let failure { throw failure }
        return identities
    }

    public func set(_ identities: [RemoteIdentity]) { self.identities = identities }
    /// Every request fails until this is called with nil.
    public func setFailure(_ error: (any Error)?) { failure = error }

    /// The account's own address and a second one, each with a signature.
    public static func demo(owner: EmailAddress) -> FakeIdentityBackend {
        let domain = owner.email.split(separator: "@").last.map(String.init) ?? "example.com"
        let name = owner.name ?? "Demo"
        return FakeIdentityBackend([
            RemoteIdentity(email: owner.email, name: name, isDefault: true, isPrimary: true, signatureHTML: """
                <div dir="ltr"><b>\(name)</b><div>Product, Northwind</div><div><a href="https://northwind.example">northwind.example</a></div></div>
                """),
            RemoteIdentity(email: "support@\(domain)", name: "Northwind Support", replyTo: "help@\(domain)", signatureHTML: """
                <table cellpadding="0"><tr><td style="border-left:3px solid #7a9c1f;padding-left:10px">\
                <span style="color:#5b6b1f;font-weight:bold">Northwind Support</span><br>We answer within one day.</td></tr></table>
                """),
        ])
    }
}

/// The owner "as the provider knows them", in memory.
public actor FakeProfileBackend: ProfileBackend {
    private var current: RemoteProfile?
    private var failure: (any Error)?

    /// - Parameter profile: nil: the server does not tell.
    public init(_ profile: RemoteProfile?) { current = profile }

    public func profile() async throws -> RemoteProfile? {
        if let failure { throw failure }
        return current
    }

    public func set(_ profile: RemoteProfile?) { current = profile }
    /// Every request fails until this is called with nil.
    public func setFailure(_ error: (any Error)?) { failure = error }

    public static func demo(owner: EmailAddress, hasPhoto: Bool) -> FakeProfileBackend {
        FakeProfileBackend(RemoteProfile(name: owner.name, photoURL: hasPhoto ? URL(string: demoPhoto) : nil))
    }

    /// A drawn face, right in the address: the demo does not touch the network.
    private static let demoPhoto = "data:image/png;base64,"
        + "iVBORw0KGgoAAAANSUhEUgAAAGAAAABgAgMAAACf9p+rAAAADFBMVEXJ3aby07g+WipKNSjStA2uAAAA+UlEQVR42u3UMQ6CMBQG4FrCwsLEJb"
        + "hEOYKDxNGj2KMwkp6CS3gPFjcMAqWRtv+Dmkh08I390ve/plDG/vXdSvu+hdAPRWzAW8QIHdEJ9Yo0NDgChQgNHREBQiiIDDShkBpog+FRTnX1"
        + "4K7h4oIw4J5Q3DSc94Ryrh0hNdDuB5EB72rNyb0vzgALhkzDyYNYwzEcDhqKcGAawK+W4aFWIMZDzSHwZchwp2ng4vdeODUUWs9HqP31RE1VwU"
        + "aoGTcgUQJKUQr34i+QaCZ/LqWIXhTwJUgcYYfkS6iJCCuEAm6D3IbEhmobchvqbVCKmPdt4C7Iz0PiQrUGTx0ozIN4W6Y6AAAAAElFTkSuQmCC"
}

/// An address book "server" in memory with a change log, so that cursors work the way a real one's do.
public actor FakeContactsBackend: ContactsBackend {
    private struct Entry { var contact: RemoteContact?; var version: Int }

    public nonisolated let lists: [ContactList]
    private var entries: [ContactList: [RemoteContactID: Entry]] = [:]
    private var version = 1
    private var oldestCursor = 0
    private var failure: (any Error)?
    /// The cursors that were asked with, in order; nil is a full read.
    public private(set) var requests: [(list: ContactList, isFull: Bool)] = []

    public init(saved: [RemoteContact] = [], other: [RemoteContact] = [], lists: [ContactList] = ContactList.allCases) {
        self.lists = lists
        entries[.saved] = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, Entry(contact: $0, version: 1)) })
        entries[.other] = Dictionary(uniqueKeysWithValues: other.map { ($0.id, Entry(contact: $0, version: 1)) })
    }

    public func changes(in list: ContactList, since cursor: SyncCursor?) async throws -> ContactChanges {
        requests.append((list, cursor == nil))
        if let failure { throw failure }
        let known = cursor.flatMap { Int(String(decoding: $0.rawValue, as: UTF8.self)) }
        if cursor != nil, known == nil || known! < oldestCursor { return .reset }
        let items = (entries[list] ?? [:]).sorted { $0.key.rawValue < $1.key.rawValue }
        return ContactChanges(upserts: items.compactMap { $0.value.version > known ?? 0 ? $0.value.contact : nil },
                              removals: known == nil ? [] : items.filter { $0.value.contact == nil && $0.value.version > known! }.map(\.key),
                              nextCursor: SyncCursor(rawValue: Data(String(version).utf8)))
    }

    public func save(_ contact: RemoteContact, in list: ContactList = .saved) {
        version += 1
        entries[list, default: [:]][contact.id] = Entry(contact: contact, version: version)
    }
    public func remove(_ id: RemoteContactID, from list: ContactList = .saved) {
        version += 1
        entries[list, default: [:]][id] = Entry(contact: nil, version: version)
    }
    /// The cursors given so far are no longer accepted, and deletions made before are forgotten.
    public func expireCursors() {
        version += 1
        oldestCursor = version
        for list in entries.keys { entries[list] = entries[list]?.filter { $0.value.contact != nil } }
    }
    /// Every request fails until this is called with nil.
    public func setFailure(_ error: (any Error)?) { failure = error }

    public static func demo() -> FakeContactsBackend {
        FakeContactsBackend(saved: [
            RemoteContact(id: .init("people/c1"), name: "Hannah Weiss", emails: ["hannah.weiss@studio-north.example", "hannah@home.example"]),
            RemoteContact(id: .init("people/c2"), name: "Marco Bellini", emails: ["marco@bellini.example"]),
            RemoteContact(id: .init("people/c3"), name: "Анна Мирова", emails: ["anna.mirova@example.org"]),
            RemoteContact(id: .init("people/c4"), name: "Priya Raman", emails: ["priya.raman@harbor.example"]),
            RemoteContact(id: .init("people/c5"), name: nil, emails: ["frontdesk@harbor.example"]),
        ], other: [
            RemoteContact(id: .init("otherContacts/o1"), name: "Harbor Billing", emails: ["billing@harbor.example"]),
            RemoteContact(id: .init("otherContacts/o2"), name: nil, emails: ["events@bellini.example"]),
        ])
    }

    /// Other people than in `demo()`, for the further mailboxes: what belongs to one mailbox must not show in another.
    public static func demoPersonal() -> FakeContactsBackend {
        FakeContactsBackend(saved: [RemoteContact(id: .init("people/c1"), name: "Helen Morgan", emails: ["helen@family.example"])],
                            other: [RemoteContact(id: .init("otherContacts/o1"), name: nil, emails: ["library@town.example"])])
    }
}
