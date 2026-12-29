import Foundation
import GRDB
import ZestCore

// Who the user writes as: addresses and signatures. The engine brings what the server has set up; everything else is the
// user's and lives only on this Mac, so the interface writes it directly.
//
// The rule for a signature that came from the server: it follows the server until the user edits it here. After that the
// user's version stays, and `restoreSignature` gives it back to the server. One deleted here does not return.

/// An address the user can put in From.
public struct SenderIdentity: Identifiable, Hashable, Sendable {
    public enum Origin: String, Sendable {
        /// The address of the account. Always there.
        case account
        /// Set up on the server and changed only there.
        case server
        /// Added by the user on this Mac.
        case local
    }
    public enum SignatureChoice: Hashable, Sendable {
        /// The same as for the default address.
        case automatic
        case none
        case chosen(SignatureID)
    }
    public var id: IdentityID
    public var email: String
    /// The one typed here, else the server's. nil: not set, see `SenderSettings.name(of:)`.
    public var name: String?
    public var replyTo: String?
    public var origin: Origin
    public var isDefault: Bool
    public var signature: SignatureChoice
}

public struct MailSignature: Identifiable, Hashable, Sendable {
    public var id: SignatureID
    public var name: String
    /// Safe to show and to send: sanitized on import, or made in the editor.
    public var html: String
    /// It came from the server.
    public var isImported: Bool
    /// It came from the server and was edited here, so changes on the server no longer reach it.
    public var isEdited: Bool
}

/// The owner of an account.
public struct AccountProfile: Hashable, Sendable {
    /// Typed by the user on this Mac. The server never changes it.
    public var ownName: String?
    public var serverName: String?
    public var photoURL: URL?
    public init(ownName: String? = nil, serverName: String? = nil, photoURL: URL? = nil) {
        self.ownName = ownName; self.serverName = serverName; self.photoURL = photoURL
    }
}

/// Everything about the sender of one account.
public struct SenderSettings: Hashable, Sendable {
    /// The default one first, then the account's address, then the others by address. Never empty for an existing account.
    public var identities: [SenderIdentity]
    /// In the order they were added.
    public var signatures: [MailSignature]
    public var profile: AccountProfile

    public init(identities: [SenderIdentity] = [], signatures: [MailSignature] = [], profile: AccountProfile = .init()) {
        self.identities = identities; self.signatures = signatures; self.profile = profile
    }

    /// The name the server gives: the one set for the account's address, else the owner's.
    public var serverName: String? { identities.first { $0.origin == .account }?.name ?? profile.serverName }

    /// The name mail from the account's address goes out under. nil: none is known, From has only the address.
    public var accountName: String? { profile.ownName ?? serverName }

    /// The name in From. An address without a name of its own goes out under the account's; nil is an address that is no
    /// longer in the list.
    public func name(of identity: SenderIdentity?) -> String? {
        guard let identity, identity.origin != .account else { return accountName }
        return identity.name ?? accountName
    }

    /// The address as it is in From.
    public func address(of identity: SenderIdentity) -> EmailAddress { EmailAddress(name: name(of: identity), email: identity.email) }

    public var defaultIdentity: SenderIdentity? { identities.first(where: \.isDefault) ?? identities.first }

    public func identity(_ email: String?) -> SenderIdentity? {
        guard let email else { return nil }
        let key = Store.addressKey(email)
        return identities.first { Store.addressKey($0.email) == key }
    }

    /// Who should answer a message: the first of the given addresses that belongs to the user. nil: none does, for
    /// example a mailing list or a blind copy.
    public func identity(among addresses: [EmailAddress]) -> SenderIdentity? {
        addresses.lazy.compactMap { identity($0.email) }.first
    }

    /// The signature a message from this address starts with.
    public func signature(of identity: SenderIdentity?) -> MailSignature? {
        switch identity?.signature {
        case let .chosen(id): signatures.first { $0.id == id }
        case .automatic where identity?.id != defaultIdentity?.id: signature(of: defaultIdentity)
        case .automatic, .none?, nil: nil
        }
    }
}

extension Store {
    // MARK: - For the interface

    public func senders(of account: AccountID) -> StoreQuery<SenderSettings> {
        query { db in try Self.senders(of: account, in: db) }
    }

    static func senders(of account: AccountID, in db: Database) throws -> SenderSettings {
        let identities = try Row.fetchAll(db, sql: """
            SELECT * FROM identity WHERE account_id = ? ORDER BY is_default DESC, origin = 'account' DESC, email_key
            """, arguments: [account]).map { row in
            let choice: SenderIdentity.SignatureChoice = switch (row["signature_mode"] as String, row["signature_id"] as SignatureID?) {
            case ("automatic", _): .automatic
            case let ("chosen", id?): .chosen(id)
            default: .none
            }
            return SenderIdentity(id: row["id"], email: row["email"], name: row["own_name"] ?? row["name"], replyTo: row["reply_to"],
                                  origin: SenderIdentity.Origin(rawValue: row["origin"]) ?? .local, isDefault: row["is_default"],
                                  signature: choice)
        }
        let signatures = try Row.fetchAll(db, sql: "SELECT * FROM signature WHERE account_id = ? AND is_deleted = 0 ORDER BY id",
                                          arguments: [account]).map { row in
            let html: String = row["html"], isImported = (row["server_key"] as String?) != nil
            return MailSignature(id: row["id"], name: row["name"], html: html, isImported: isImported,
                                 isEdited: isImported && html != row["server_html"] as String?)
        }
        let profile = try Row.fetchOne(db, sql: "SELECT own_name, display_name, photo_url FROM account WHERE id = ?", arguments: [account]).map { row in
            AccountProfile(ownName: row["own_name"], serverName: nonEmpty(row["display_name"]),
                           photoURL: (row["photo_url"] as String?).flatMap(URL.init(string:)))
        }
        return SenderSettings(identities: identities, signatures: signatures, profile: profile ?? AccountProfile())
    }

    /// The owner's name, typed by the user. Empty: the server's is used again.
    public func setAccountName(_ name: String?, of account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE account SET own_name = ? WHERE id = ?", arguments: [Self.nonEmpty(name), account])
        }
    }

    /// Adds an address to write from. One that is already there only gets the new name.
    @discardableResult
    public func addIdentity(name: String?, email: String, account: AccountID) async throws -> IdentityID {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines), key = Self.addressKey(email)
        return try await write { db in
            try db.execute(sql: """
                INSERT INTO identity (account_id, email, email_key, name, origin) VALUES (?, ?, ?, ?, 'local')
                ON CONFLICT (account_id, email_key) DO UPDATE SET name = excluded.name
                """, arguments: [account, email, key, Self.nonEmpty(name)])
            return try IdentityID.fetchOne(db, sql: "SELECT id FROM identity WHERE account_id = ? AND email_key = ?",
                                           arguments: [account, key])!
        }
    }

    /// The name in From. The name of the account's own address is the account's. For another address set up on the server the
    /// typed name stays over the server's; empty: the server's is used again.
    public func renameIdentity(_ id: IdentityID, to name: String?) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE account SET own_name = ? WHERE id = (SELECT account_id FROM identity WHERE id = ? AND origin = 'account')",
                           arguments: [Self.nonEmpty(name), id])
            guard db.changesCount == 0 else { return }
            try db.execute(sql: """
                UPDATE identity SET own_name = CASE WHEN origin = 'server' THEN ?1 END,
                    name = CASE WHEN origin = 'server' THEN name ELSE ?1 END WHERE id = ?2
                """, arguments: [Self.nonEmpty(name), id])
        }
    }

    /// Only one added by the user can be removed.
    public func removeIdentity(_ id: IdentityID) async throws {
        try await write { db in
            guard let account = try AccountID.fetchOne(db, sql: "SELECT account_id FROM identity WHERE id = ? AND origin = 'local'",
                                                       arguments: [id]) else { return }
            try db.execute(sql: "DELETE FROM identity WHERE id = ?", arguments: [id])
            try Self.ensureDefaultIdentity(of: account, in: db)
        }
    }

    public func setDefaultIdentity(_ id: IdentityID) async throws {
        try await write { db in
            try db.execute(sql: """
                UPDATE identity SET is_default = (id = ?1) WHERE account_id = (SELECT account_id FROM identity WHERE id = ?1)
                """, arguments: [id])
        }
    }

    /// The signature messages from this address start with.
    public func setSignature(_ choice: SenderIdentity.SignatureChoice, of identity: IdentityID) async throws {
        try await write { db in try Self.setSignature(choice, of: identity, in: db) }
    }

    private static func setSignature(_ choice: SenderIdentity.SignatureChoice, of identity: IdentityID, in db: Database) throws {
        let (mode, signature): (String, SignatureID?) = switch choice {
        case .automatic: ("automatic", nil)
        case .none: ("none", nil)
        case let .chosen(id): ("chosen", id)
        }
        // A signature of another account cannot be chosen.
        try db.execute(sql: """
            UPDATE identity SET signature_mode = ?1, signature_id = ?2 WHERE id = ?3
              AND (?2 IS NULL OR account_id = (SELECT account_id FROM signature WHERE id = ?2))
            """, arguments: [mode, signature, identity])
    }

    /// - Parameter html: from the editor or `MessageSignature.html(_:)`, that is safe.
    /// - Parameter isDefault: the default address gets it if it has no signature yet.
    @discardableResult
    public func addSignature(name: String, html: String, account: AccountID, isDefault: Bool = false) async throws -> SignatureID {
        try await write { db in try Self.addSignature(name: name, html: html, account: account, isDefault: isDefault, in: db) }
    }

    private static func addSignature(name: String, html: String, account: AccountID, isDefault: Bool, in db: Database) throws -> SignatureID {
        try db.execute(sql: "INSERT INTO signature (account_id, name, html) VALUES (?, ?, ?)", arguments: [account, name, html])
        let id = SignatureID(rawValue: db.lastInsertedRowID)
        if isDefault, let identity = try senders(of: account, in: db).defaultIdentity, identity.signature == .automatic {
            try setSignature(.chosen(id), of: identity.id, in: db)
        }
        return id
    }

    /// Takes over the only signature earlier versions had. A repeated call with the same text does nothing: the caller may
    /// have been interrupted before it forgot the old one.
    public func adoptSignature(html: String, account: AccountID) async throws {
        try await write { db in
            let isKnown = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM signature WHERE account_id = ? AND server_key IS NULL AND html = ?)",
                                            arguments: [account, html]) ?? false
            guard !isKnown else { return }
            let id = try Self.addSignature(name: "Signature", html: html, account: account, isDefault: false, in: db)
            // What the user wrote here wins over what the server may already have brought.
            if let identity = try Self.senders(of: account, in: db).defaultIdentity {
                try Self.setSignature(.chosen(id), of: identity.id, in: db)
            }
        }
    }

    public func updateSignature(_ id: SignatureID, name: String, html: String) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE signature SET name = ?, html = ? WHERE id = ?", arguments: [name, html, id])
        }
    }

    /// Drops the user's edits of an imported signature: it follows the server again.
    public func restoreSignature(_ id: SignatureID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE signature SET html = server_html WHERE id = ? AND server_html IS NOT NULL", arguments: [id])
        }
    }

    public func removeSignature(_ id: SignatureID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE identity SET signature_mode = 'none', signature_id = NULL WHERE signature_id = ?", arguments: [id])
            try db.execute(sql: "UPDATE signature SET is_deleted = 1 WHERE id = ? AND server_key IS NOT NULL", arguments: [id])
            try db.execute(sql: "DELETE FROM signature WHERE id = ? AND server_key IS NULL", arguments: [id])
        }
    }

    // MARK: - For the engine

    /// Brings the addresses and their signatures to what the server has.
    /// - Parameter identities: the signatures are already sanitized.
    package func replaceServerIdentities(_ identities: [RemoteIdentity], account: AccountID) async throws {
        try await write { db in
            let owner = try String.fetchOne(db, sql: "SELECT email_key FROM identity WHERE account_id = ? AND origin = 'account'",
                                            arguments: [account])
            var keys: [String] = [], defaultKey: String?
            for item in identities {
                let key = Self.addressKey(item.email)
                guard !key.isEmpty, !keys.contains(key) else { continue }
                keys.append(key)
                if item.isDefault { defaultKey = key }
                try db.execute(sql: """
                    INSERT INTO identity (account_id, email, email_key, name, reply_to, origin) VALUES (?, ?, ?, ?, ?, 'server')
                    ON CONFLICT (account_id, email_key) DO UPDATE SET name = excluded.name,
                        reply_to = excluded.reply_to, origin = CASE WHEN origin = 'account' THEN origin ELSE 'server' END
                    """, arguments: [account, item.email, key, Self.nonEmpty(item.name), Self.nonEmpty(item.replyTo)])
                try Self.importSignature(item, key: key, account: account, in: db)
            }
            let known = databaseQuestionMarks(count: keys.count)
            try db.execute(sql: "DELETE FROM identity WHERE account_id = ? AND origin = 'server' AND email_key NOT IN (\(known))",
                           arguments: [account] + StatementArguments(keys))
            // The server no longer has the signature: an unedited copy goes with it, an edited one becomes the user's own.
            let signed = identities.filter { Self.nonEmpty($0.signatureHTML) != nil }.map { Self.addressKey($0.email) }
            let gone = "account_id = ? AND server_key IS NOT NULL AND server_key NOT IN (\(databaseQuestionMarks(count: signed.count)))"
            let arguments: StatementArguments = [account] + StatementArguments(signed)
            try db.execute(sql: "DELETE FROM signature WHERE \(gone) AND (html = server_html OR is_deleted = 1)", arguments: arguments)
            try db.execute(sql: "UPDATE signature SET server_key = NULL, server_html = NULL WHERE \(gone)", arguments: arguments)

            if let key = defaultKey ?? owner {
                try db.execute(sql: "UPDATE identity SET is_default = (email_key = ?) WHERE account_id = ?", arguments: [key, account])
            }
            try Self.ensureDefaultIdentity(of: account, in: db)
        }
    }

    /// The name and the photo of the owner on the server. A name the server did not tell stays as it was.
    package func updateServerProfile(_ profile: RemoteProfile, account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE account SET display_name = COALESCE(?, display_name), photo_url = ? WHERE id = ?",
                           arguments: [Self.nonEmpty(profile.name), profile.photoURL?.absoluteString, account])
        }
    }

    private static func importSignature(_ item: RemoteIdentity, key: String, account: AccountID, in db: Database) throws {
        guard let html = nonEmpty(item.signatureHTML) else { return }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM signature WHERE account_id = ? AND server_key = ?)", arguments: [account, key]) == true {
            return try db.execute(sql: """
                UPDATE signature SET html = CASE WHEN html = server_html THEN ?1 ELSE html END, server_html = ?1
                WHERE account_id = ?2 AND server_key = ?3
                """, arguments: [html, account, key])
        }
        try db.execute(sql: "INSERT INTO signature (account_id, name, html, server_key, server_html) VALUES (?, ?, ?, ?, ?)",
                       arguments: [account, item.email, html, key, html])
        let id = SignatureID(rawValue: db.lastInsertedRowID)
        // Only where the user has not decided yet.
        try db.execute(sql: """
            UPDATE identity SET signature_mode = 'chosen', signature_id = ? WHERE account_id = ? AND email_key = ? AND signature_mode = 'automatic'
            """, arguments: [id, account, key])
    }

    static func ensureAccountIdentity(of account: AccountID, email: String, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO identity (account_id, email, email_key, origin) VALUES (?, ?, ?, 'account') ON CONFLICT (account_id, email_key) DO NOTHING
            """, arguments: [account, email, addressKey(email)])
        try ensureDefaultIdentity(of: account, in: db)
    }

    private static func ensureDefaultIdentity(of account: AccountID, in db: Database) throws {
        try db.execute(sql: """
            UPDATE identity SET is_default = 1 WHERE account_id = ?1 AND origin = 'account'
              AND NOT EXISTS (SELECT 1 FROM identity WHERE account_id = ?1 AND is_default = 1)
            """, arguments: [account])
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
