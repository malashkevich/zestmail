import ZestAuth
import ZestCore
import Foundation
import Synchronization

/// Everything one mailbox needs to work without signing in again. Stored as a single Keychain item.
struct StoredTokens: Codable, Sendable, Equatable {
    var email: String
    var refreshToken: String
    var accessToken: String?
    var expiresAt: Date?
}

/// Token storage, one entry per mailbox. Keychain in the app, memory in tests. The letter case of an address does
/// not matter.
protocol TokenStore: Sendable {
    /// The addresses that have an entry, lowercased.
    func emails() throws -> [String]
    func load(email: String) throws -> StoredTokens?
    /// Replaces the entry of `tokens.email`.
    func save(_ tokens: StoredTokens) throws
    func delete(email: String) throws

    /// The only entry of the versions that knew one mailbox. `GoogleConnector` moves it under its address.
    func loadLegacy() throws -> StoredTokens?
    func deleteLegacy() throws
}

final class InMemoryTokenStore: TokenStore {
    private struct State {
        var entries: [String: StoredTokens] = [:]
        var legacy: StoredTokens?
    }

    private let state: Mutex<State>

    init(_ tokens: StoredTokens..., legacy: StoredTokens? = nil) {
        let entries = Dictionary(tokens.map { ($0.email.lowercased(), $0) }, uniquingKeysWith: { $1 })
        state = Mutex(State(entries: entries, legacy: legacy))
    }

    func emails() throws -> [String] { state.withLock { Array($0.entries.keys) } }
    func load(email: String) throws -> StoredTokens? { state.withLock { $0.entries[email.lowercased()] } }
    func save(_ tokens: StoredTokens) throws { state.withLock { $0.entries[tokens.email.lowercased()] = tokens } }
    func delete(email: String) throws { state.withLock { $0.entries[email.lowercased()] = nil } }
    func loadLegacy() throws -> StoredTokens? { state.withLock { $0.legacy } }
    func deleteLegacy() throws { state.withLock { $0.legacy = nil } }
}

/// The `StoredTokens` JSON in Keychain: one item per mailbox, the item's account is the address.
struct KeychainTokenStore: TokenStore {
    private static let service = "app.zestmail.oauth"
    /// The account of the single item of earlier versions. Not an address, so it cannot clash with a mailbox.
    private static let legacyAccount = "google"

    private func item(_ account: String) -> KeychainItem {
        KeychainItem(service: Self.service, account: account.lowercased(), label: "ZestMail Mail — Google")
    }

    private func load(account: String) throws -> StoredTokens? {
        try item(account).load().flatMap { try? JSONDecoder().decode(StoredTokens.self, from: $0) }
    }

    func emails() throws -> [String] {
        try KeychainItem.accounts(service: Self.service).filter { $0 != Self.legacyAccount }
    }

    func load(email: String) throws -> StoredTokens? { try load(account: email) }
    func save(_ tokens: StoredTokens) throws { try item(tokens.email).save(JSONEncoder().encode(tokens)) }
    func delete(email: String) throws { try item(email).delete() }
    func loadLegacy() throws -> StoredTokens? { try load(account: Self.legacyAccount) }
    func deleteLegacy() throws { try item(Self.legacyAccount).delete() }
}
