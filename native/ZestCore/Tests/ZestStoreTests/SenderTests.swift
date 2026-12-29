import Foundation
import GRDB
import Testing
import ZestCore
@testable import ZestStore

private func remote(_ email: String, _ signature: String? = nil, name: String? = nil, isDefault: Bool = false) -> RemoteIdentity {
    RemoteIdentity(email: email, name: name, isDefault: isDefault, isPrimary: email == "me@example.com", signatureHTML: signature)
}

struct SenderTests {
    let store: Store
    let account: AccountID

    init() async throws {
        store = try Store.inMemory()
        account = try await store.openAccount(kind: "test", email: "me@example.com")
    }

    private func senders() async throws -> SenderSettings { try await store.senders(of: account).fetch() }

    @Test func accountAddressIsAlwaysThere() async throws {
        try await store.openAccount(kind: "test", email: "me@example.com")
        let own = try #require(try await senders().identities.first)
        #expect(try await senders().identities.count == 1 && own.origin == .account && own.isDefault)
        try await store.removeIdentity(own.id)
        #expect(try await senders().identities.count == 1)
    }

    /// The database of an earlier version: every account gets its own address.
    @Test func migrationGivesOldAccountsAnIdentity() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "v9-reminders")
        try queue.write { try $0.execute(sql: "INSERT INTO account (kind, email, created_at) VALUES ('test', 'Old@Example.com', 0)") }
        try Schema.migrator.migrate(queue)
        let row = try #require(try queue.read { try Row.fetchOne($0, sql: "SELECT * FROM identity") })
        #expect(row["email"] == "Old@Example.com" && row["email_key"] == "old@example.com" && row["is_default"] == true && row["origin"] == "account")
    }

    @Test func addressesByHand() async throws {
        let id = try await store.addIdentity(name: " Sales ", email: " Sales@Example.com ", account: account)
        #expect(try await store.addIdentity(name: "Shop", email: "sales@example.com", account: account) == id)
        try await store.setDefaultIdentity(id)
        var all = try await senders()
        #expect(all.identities.map(\.email) == ["Sales@Example.com", "me@example.com"] && all.defaultIdentity?.name == "Shop")
        #expect(all.identity("SALES@example.com")?.id == id)
        #expect(all.identity(among: [EmailAddress(email: "x@example.com"), EmailAddress(email: "sales@example.com")])?.id == id)
        // Mail from the address is the user's own.
        #expect(try await store.ownAddresses(of: account) == ["me@example.com", "sales@example.com"])
        try await store.removeIdentity(id)
        all = try await senders()
        #expect(all.identities.count == 1 && all.defaultIdentity?.email == "me@example.com")
    }

    @Test func signaturesOfAddresses() async throws {
        let sales = try await store.addIdentity(name: nil, email: "sales@example.com", account: account)
        let main = try await store.addSignature(name: "Main", html: "<p>Me</p>", account: account, isDefault: true)
        let short = try await store.addSignature(name: "Short", html: "<p>M</p>", account: account)
        func signature(_ email: String) async throws -> SignatureID? { let all = try await senders(); return all.signature(of: all.identity(email))?.id }
        // An address without a choice of its own signs like the default one.
        #expect(try await signature("me@example.com") == main)
        #expect(try await signature("sales@example.com") == main)
        try await store.setSignature(.chosen(short), of: sales)
        #expect(try await signature("sales@example.com") == short)
        try await store.setSignature(.none, of: sales)
        #expect(try await signature("sales@example.com") == nil)
        try await store.setSignature(.chosen(short), of: sales)
        try await store.removeSignature(short)
        #expect(try await signature("sales@example.com") == nil)
        #expect(try await senders().signatures.map(\.name) == ["Main"])

        let other = try await store.openAccount(kind: "test", email: "other@example.com")
        let foreign = try #require(try await store.senders(of: other).fetch().identities.first)
        try await store.setSignature(.chosen(main), of: foreign.id)
        #expect(try await store.senders(of: other).fetch().identities.first?.signature == .automatic)
    }

    @Test func signatureOfAnEarlierVersionIsTakenOverOnce() async throws {
        try await store.replaceServerIdentities([remote("me@example.com", "<p>Server</p>", isDefault: true)], account: account)
        for _ in 0..<2 { try await store.adoptSignature(html: "<p>Old</p>", account: account) }
        let all = try await senders()
        #expect(all.signatures.map(\.html) == ["<p>Server</p>", "<p>Old</p>"] && all.signature(of: all.defaultIdentity)?.html == "<p>Old</p>")
    }

    @Test func serverSignatureFollowsTheServerUntilEdited() async throws {
        func sync(_ signature: String?) async throws {
            try await store.replaceServerIdentities([remote("me@example.com", signature, name: "Me", isDefault: true)], account: account)
        }
        func html() async throws -> [String] { try await senders().signatures.map(\.html) }
        try await sync("<p>1</p>")
        let id = try #require(try await senders().signatures.first).id
        let first = try await senders()
        #expect(first.signature(of: first.defaultIdentity)?.id == id && first.signatures[0].isImported && !first.signatures[0].isEdited)
        try await sync("<p>2</p>")
        #expect(try await html() == ["<p>2</p>"])

        try await store.updateSignature(id, name: "Mine", html: "<p>mine</p>")
        try await sync("<p>3</p>")
        let edited = try await senders().signatures
        #expect(edited.map(\.html) == ["<p>mine</p>"] && edited[0].isEdited && edited[0].name == "Mine")
        try await store.restoreSignature(id)
        #expect(try await html() == ["<p>3</p>"])
        try await sync("<p>4</p>")
        #expect(try await html() == ["<p>4</p>"])

        // Deleted here: does not come back while the server has it.
        try await store.removeSignature(id)
        try await sync("<p>5</p>")
        #expect(try await html().isEmpty)
        try await sync(nil)
        try await sync("<p>6</p>")
        #expect(try await html() == ["<p>6</p>"])
        // Gone from the server: an edited one stays as the user's own.
        let again = try #require(try await senders().signatures.first)
        try await store.updateSignature(again.id, name: "Kept", html: "<p>kept</p>")
        try await sync(nil)
        #expect(try await senders().signatures.map(\.isImported) == [false])
    }

    @Test func serverAddressesComeAndGo() async throws {
        try await store.addIdentity(name: "Hand", email: "hand@example.com", account: account)
        try await store.replaceServerIdentities([remote("me@example.com", name: "Me"), remote("Alias@example.com", name: "A", isDefault: true)], account: account)
        #expect(try await senders().identities.map(\.email) == ["Alias@example.com", "me@example.com", "hand@example.com"])
        try await store.replaceServerIdentities([remote("me@example.com")], account: account)
        let all = try await senders()
        // Neither does a name the server stopped giving: the account's is used then.
        #expect(all.identities.map(\.email) == ["me@example.com", "hand@example.com"] && all.defaultIdentity?.name == nil)
    }

    @Test func accountNameIsTheUsersThenTheServers() async throws {
        let photo = try #require(URL(string: "https://photos.example/me"))
        func sync(_ name: String?, photo: URL? = nil, address: String? = nil) async throws {
            try await store.updateServerProfile(RemoteProfile(name: name, photoURL: photo), account: account)
            try await store.replaceServerIdentities([remote("me@example.com", name: address, isDefault: true), remote("alias@example.com"),
                                                     remote("sales@example.com", name: "Sales")], account: account)
        }
        /// Of the account, of an address without a name and of one with its own.
        func names() async throws -> [String?] {
            let all = try await senders()
            return ["me@example.com", "alias@example.com", "sales@example.com"].map { all.name(of: all.identity($0)) }
        }
        #expect(try await senders().accountName == nil)
        try await sync("Google", photo: photo)
        #expect(try await names() == ["Google", "Google", "Sales"])
        #expect(try await senders().profile == AccountProfile(serverName: "Google", photoURL: photo))
        // The name set for the address itself is closer than the owner's.
        try await sync("Google", address: "Address")
        #expect(try await names() == ["Address", "Address", "Sales"])
        #expect(try await senders().profile.photoURL == nil)

        try await store.setAccountName("  Mine ", of: account)
        try await sync("Renamed", address: "Address")
        #expect(try await names() == ["Mine", "Mine", "Sales"])
        // Cleared: the server's again. An answer without a name takes nothing away.
        try await store.setAccountName(" ", of: account)
        try await sync(nil)
        #expect(try await names() == ["Renamed", "Renamed", "Sales"])

        // The account's address has no other name to change.
        let own = try #require(try await senders().identities.first { $0.origin == .account })
        try await store.renameIdentity(own.id, to: "By address")
        #expect(try await senders().profile.ownName == "By address")
        #expect(try await names() == ["By address", "By address", "Sales"])

        // A name typed for an address of the server stays over the server's, and an empty one gives the server's back.
        let sales = try #require(try await senders().identity("sales@example.com"))
        try await store.renameIdentity(sales.id, to: "Typed")
        try await sync("Renamed")
        #expect(try await names() == ["By address", "By address", "Typed"])
        try await store.renameIdentity(sales.id, to: "")
        #expect(try await names() == ["By address", "By address", "Sales"])
    }

    /// Before, a name typed for the account's address was kept with the address. Only with a password was it surely typed.
    @Test func migrationKeepsTheTypedName() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "v17-categories")
        try queue.write { db in
            for (id, kind) in [(1, "imap"), (2, "gmail")] {
                try db.execute(sql: "INSERT INTO account (id, kind, email, created_at) VALUES (?, ?, 'me@example.com', 0)", arguments: [id, kind])
                try db.execute(sql: "INSERT INTO identity (account_id, email, email_key, name, origin) VALUES (?, 'me@example.com', 'me@example.com', 'Me', 'account')",
                               arguments: [id])
            }
        }
        try Schema.migrator.migrate(queue)
        let rows = try queue.read { try Row.fetchAll($0, sql: "SELECT a.own_name, i.name FROM account a JOIN identity i ON i.account_id = a.id ORDER BY a.id") }
        #expect(rows.map { $0["own_name"] as String? } == ["Me", nil] && rows.map { $0["name"] as String? } == [nil, "Me"])
    }
}

struct ContactTests {
    private func contact(_ id: String, _ name: String?, _ emails: String...) -> RemoteContact { RemoteContact(id: .init(id), name: name, emails: emails) }

    @Test func serverListAndLocalEdits() async throws {
        let store = try Store.inMemory(), account = try await store.openAccount(kind: "test", email: "me@example.com")
        func all() async throws -> [Contact] { try await store.contacts().fetch() }
        try await store.applyContacts(ContactChanges(upserts: [contact("1", "Ann", "ann@example.com", "ANN@example.com"), contact("2", "Bob", "bob@example.com"),
                                                               contact("3", nil, "eve@example.com")], nextCursor: SyncCursor(rawValue: Data("a".utf8))),
                                      in: .saved, isFull: true, account: account)
        try await store.applyContacts(ContactChanges(upserts: [contact("1", nil, "list@example.com")]), in: .other, isFull: true, account: account)
        #expect(try await store.contactCursor(of: .saved, account: account) == SyncCursor(rawValue: Data("a".utf8)))
        #expect(try await all().map(\.emails) == [["ann@example.com"], ["bob@example.com"], ["eve@example.com"], ["list@example.com"]])
        #expect(try await store.inboxState(of: account).fetch().savedContacts == ["ann@example.com", "bob@example.com", "eve@example.com"])

        // Only the edited part stops following the server.
        let ann = try await all()[0]
        try await store.updateContact(ann.id, name: "Annie", emails: ann.emails, note: "Met in May")
        try await store.applyContacts(ContactChanges(upserts: [contact("1", "Anna", "ann@new.example")], removals: [.init("2")]), in: .saved, isFull: false, account: account)
        var now = try await all()
        #expect(now.map(\.name) == ["Annie", nil, nil] && now[0].emails == ["ann@new.example"] && now[0].isEdited && now[0].note == "Met in May")
        try await store.removeContact(ann.id)
        #expect(try await all().count == 3)
        try await store.restoreContact(ann.id)
        #expect(try await all()[0].name == "Anna")
        // The same id in the other list is another contact.
        #expect(try await all().filter { $0.kind == .other }.count == 1)

        // Gone from a full list: the note keeps Ann, Eve goes.
        try await store.applyContacts(ContactChanges(), in: .saved, isFull: true, account: account)
        now = try await all()
        #expect(now.map(\.kind) == [.local, .other] && now[0].name == "Anna" && now[0].id == ann.id)
        try await store.removeContact(ann.id)
        #expect(try await all().count == 1)
    }

    @Test func peopleAreJoinedByAddress() {
        func contact(_ id: Int64, _ account: Int64, _ kind: Contact.Kind, _ name: String?, _ emails: String...) -> Contact {
            Contact(id: .init(rawValue: id), accountID: .init(rawValue: account), kind: kind, name: name, emails: emails, note: "", isEdited: false)
        }
        let people = AddressBook.people([
            contact(1, 1, .other, nil, "ann@example.com"), contact(2, 1, .saved, "Ann", "Ann@example.com", "ann@home.example"),
            contact(3, 2, .saved, "Ann B.", "ann@home.example"), contact(4, 1, .local, "Zed", "zed@example.com"),
            // Two contacts of one list with a common address stay apart.
            contact(5, 1, .saved, "Office", "zed@example.com"), contact(6, 1, .saved, "Reception", "zed@example.com"),
        ])
        #expect(people.map(\.displayName) == ["Ann", "Reception", "Zed"])
        #expect(people[0].contacts.map(\.id.rawValue) == [2, 3, 1] && people[0].emails == ["Ann@example.com", "ann@home.example"])
        #expect(people[2].contacts.map(\.id.rawValue) == [4, 5])
    }

    @Test(arguments: [ContainerKind.labels, .folders]) func conversationsWithAPerson(_ kind: ContainerKind) async throws {
        let box = try await makeBox(kind)
        let ann = EmailAddress(name: "Ann", email: "Ann@example.com"), longer = EmailAddress(email: "joann@example.com")
        try await box.page([header("1", date: 1, subject: "Old", thread: "t", from: ann), header("2", date: 2, subject: "New", refs: ["1@x"], thread: "t", from: ann),
                            header("3", date: 3, subject: "Other", thread: "u", from: longer), header("4", date: 4, subject: "Solo", thread: "v", from: ann)])
        try await box.page([header("5", in: ["trash"], date: 5, subject: "Trashed", thread: "w", from: ann)], in: "trash")
        #expect(try await box.store.conversations(with: ["ann@EXAMPLE.com"]).fetch().map(\.row.subject) == ["Solo", "New"])
        #expect(try await box.store.conversations(with: ["ann@example.com"], limit: 1).fetch().count == 1)
        #expect(try await box.store.conversations(with: []).fetch().isEmpty)
    }
}
