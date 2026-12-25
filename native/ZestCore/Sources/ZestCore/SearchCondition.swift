import Foundation

/// One condition of a search besides the words: what an operator such as `from:` or `is:unread` means, free of any
/// provider's syntax. All conditions of a query must hold.
///
/// A piece of text in a condition matches consecutive words, the last of them by its beginning: "lee exam" is in
/// "ann.lee@example.com". Servers match more loosely or more strictly; the exact check is in the local database.
public struct SearchCondition: Sendable, Hashable, Codable {
    public enum Test: Sendable, Hashable, Codable {
        /// Any of the names or parts of addresses, in the fields of the role.
        case person([String], ParticipantRole)
        case subject(String)
        /// Anywhere in the message. Only for negation: the words to find are the text of the query.
        case text(String)
        /// A part of an attachment's name.
        case filename(String)
        case hasAttachment, isUnread, isFlagged
        /// From the first moment up to the second, without it. nil: no limit on that side; at least one is there.
        case date(from: Date?, until: Date?)
        /// Something only this Mac knows. Servers are not asked about it.
        case local(LocalMark)
    }

    public enum LocalMark: String, Sendable, Hashable, Codable, CaseIterable {
        /// The sender is one of the user's VIPs.
        case vip
        /// Sent to a mailing list, see `ListHeaders.isBulk`.
        case mailingList
        /// Carries an event. Known once the body is loaded.
        case invitation
    }

    public var test: Test
    public var isNegated: Bool
    public init(_ test: Test, isNegated: Bool = false) { self.test = test; self.isNegated = isNegated }

    /// No server can check it.
    public var isLocal: Bool { if case .local = test { true } else { false } }
}
