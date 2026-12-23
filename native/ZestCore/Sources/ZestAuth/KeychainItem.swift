import Foundation
import Security

package struct KeychainError: Error, Sendable, Equatable, LocalizedError {
    package var status: OSStatus
    package init(status: OSStatus) { self.status = status }
    package var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
        return "Couldn’t use the Keychain to stay signed in: \(reason) (\(status))"
    }
}

/// One generic password in the user's Keychain.
package struct KeychainItem: Sendable {
    package var service: String
    package var account: String
    package var label: String

    package init(service: String, account: String, label: String) {
        self.service = service; self.account = account; self.label = label
    }

    /// The `account` of every item of the service. Reads only attributes, not the passwords: the file-based
    /// Keychain cannot return the data of several items at once.
    package static func accounts(service: String) throws -> [String] {
        let request: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw KeychainError(status: status) }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// nil if there is no such item.
    package func load() throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return data
    }

    package func save(_ data: Data) throws {
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError(status: update) }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = label
        let add = SecItemAdd(item as CFDictionary, nil)
        guard add == errSecSuccess else { throw KeychainError(status: add) }
    }

    package func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
