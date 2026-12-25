/// What kind of mail a conversation is. Every conversation is exactly one of these.
public enum InboxCategory: String, Sendable, Hashable, Codable, CaseIterable {
    case people, notifications, newsletters

    public var title: String {
        switch self {
        case .people: "People"
        case .notifications: "Notifications"
        case .newsletters: "Newsletters"
        }
    }
}
