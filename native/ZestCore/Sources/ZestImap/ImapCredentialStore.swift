import Foundation
import Synchronization
import ZestAuth

/// Everything one mailbox needs to open again. Stored as a single Keychain item.
struct StoredMailbox: Codable, Sendable, Equatable {
    var email: String
    var password: String
    var settings: ImapServerSettings

    var credentials: ImapCredentials { ImapCredentials(email: email, secret: .password(password), settings: settings) }
}

/// Keychain in the app, memory in tests. The letter case of an address does not matter.
protocol ImapCredentialStore: Sendable {
    /// The addresses that have an entry, lowercased.
    func emails() throws -> [String]
    func load(email: String) throws -> StoredMailbox?
    /// Replaces the entry of `mailbox.email`.
    func save(_ mailbox: StoredMailbox) throws
    func delete(email: String) throws
}

final class InMemoryImapCredentialStore: ImapCredentialStore {
    private let entries: Mutex<[String: StoredMailbox]>

    init(_ mailboxes: StoredMailbox...) {
        entries = Mutex(Dictionary(mailboxes.map { ($0.email.lowercased(), $0) }, uniquingKeysWith: { $1 }))
    }

    func emails() throws -> [String] { entries.withLock { Array($0.keys) } }
    func load(email: String) throws -> StoredMailbox? { entries.withLock { $0[email.lowercased()] } }
    func save(_ mailbox: StoredMailbox) throws { entries.withLock { $0[mailbox.email.lowercased()] = mailbox } }
    func delete(email: String) throws { entries.withLock { $0[email.lowercased()] = nil } }
}

/// The `StoredMailbox` JSON in Keychain: one item per mailbox, the item's account is the address.
struct KeychainImapCredentialStore: ImapCredentialStore {
    private static let service = "app.zestmail.imap"

    private func item(_ email: String) -> KeychainItem {
        KeychainItem(service: Self.service, account: email.lowercased(), label: "ZestMail Mail — IMAP")
    }

    func emails() throws -> [String] { try KeychainItem.accounts(service: Self.service) }
    func load(email: String) throws -> StoredMailbox? {
        try item(email).load().flatMap { try? JSONDecoder().decode(StoredMailbox.self, from: $0) }
    }
    func save(_ mailbox: StoredMailbox) throws { try item(mailbox.email).save(JSONEncoder().encode(mailbox)) }
    func delete(email: String) throws { try item(email).delete() }
}
