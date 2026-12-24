import Foundation

// Blocking on the server. A capability of a connected account (`ConnectedAccount.filters`): without it blocked mail is moved
// only while the app is running.

public struct RemoteFilterID: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

/// What the server does with mail from a blocked sender.
public enum BlockedMailPlace: String, Sendable, Codable, CaseIterable {
    case trash, junk
}

public protocol FilterBackend: Sendable {
    /// Whether the server can block this sender. Otherwise only this Mac does.
    func canBlock(_ sender: SenderKey) -> Bool
    /// Makes the server keep mail from the sender out of Inbox. If there is such a filter already, returns it.
    /// - Parameter place: where the mail should go. A server that can only keep it out of Inbox does that much, and the app
    ///   moves the mail when it sees it.
    func block(_ sender: SenderKey, to place: BlockedMailPlace) async throws -> RemoteFilterID
    /// A filter that is already gone is not an error.
    func removeFilter(_ id: RemoteFilterID) async throws
}

public enum FilterError: Error, Sendable, Equatable {
    /// The user signed in before the app asked for this access, or unticked it. Signing in again fixes it.
    case accessNotGranted
    /// The service is switched off for the app's project or for the user's organization. The text is the provider's.
    case serviceUnavailable(String)
}
