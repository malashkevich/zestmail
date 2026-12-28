import Foundation

/// Interface settings of one mailbox. Kept by address, not by database id: ids are reused, and an in-memory
/// database starts them over.
struct MailboxSettings {
    enum Key: String, CaseIterable {
        /// Senders whose remote images are always shown.
        case remoteImageSenders = "reader.remoteImageSenders"
        case collapsedSections = "list.collapsedSections"
        case hubspotPanelOpen = "hubspot.panelOpen"
        /// Domains HubSpot is not shown for. Absent until the user changes the list.
        case hubspotHiddenDomains = "hubspot.hiddenDomains"
        case personPanelOpen = "person.panelOpen"
        /// Plain text, of versions that had only one. It moves to the database at the first launch.
        case signature = "compose.signature"
        /// What was searched for, newest first.
        case recentSearches = "search.recent"
    }

    private let defaults: UserDefaults
    private let mailbox: String

    init(defaults: UserDefaults, kind: String, email: String) {
        self.defaults = defaults
        mailbox = "\(kind):\(email.lowercased())"
    }

    private func name(_ key: Key) -> String { "mailbox/\(mailbox)/\(key.rawValue)" }

    func has(_ key: Key) -> Bool { defaults.object(forKey: name(key)) != nil }
    func strings(_ key: Key) -> [String] { defaults.stringArray(forKey: name(key)) ?? [] }
    func string(_ key: Key) -> String? { defaults.string(forKey: name(key)) }
    func bool(_ key: Key) -> Bool? { defaults.object(forKey: name(key)) as? Bool }
    func remove(_ key: Key) { defaults.removeObject(forKey: name(key)) }
    func set(_ value: Any, for key: Key) { defaults.set(value, forKey: name(key)) }

    /// The mailbox is no longer on this Mac.
    func removeAll() {
        for key in Key.allCases { defaults.removeObject(forKey: name(key)) }
    }

    /// Versions that knew one mailbox kept these settings without an address. They belong to the mailbox that was
    /// there first; after that nothing is left to take over.
    func adoptSharedValues() {
        for key in Key.allCases {
            guard let value = defaults.object(forKey: key.rawValue) else { continue }
            if defaults.object(forKey: name(key)) == nil { set(value, for: key) }
            defaults.removeObject(forKey: key.rawValue)
        }
    }
}
