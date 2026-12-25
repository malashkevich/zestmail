import ZestCore

/// A section of Inbox, in the order they stand in the list.
public enum InboxGroup: String, Sendable, Hashable, Codable, CaseIterable {
    /// What the user has marked, asked to be reminded of, or whose sender they have chosen.
    case important
    /// Smart: what has not been looked at yet, by its category.
    case people, notifications, newsletters
    /// Classic: everything that has not been looked at yet.
    case new
    case seen

    public init(_ category: InboxCategory) {
        self = switch category {
        case .people: .people
        case .notifications: .notifications
        case .newsletters: .newsletters
        }
    }

    /// nil: the section has mail of every category.
    public var category: InboxCategory? { InboxCategory(rawValue: rawValue) }
}

extension InboxClassification {
    /// The section of the Smart list.
    /// - Parameters:
    ///   - isNew: the conversation has not been looked at yet.
    ///   - hasReturned: it is back from a snooze, or because nobody has replied.
    public func group(isNew: Bool, hasReturned: Bool = false) -> InboxGroup {
        // Mail marked by hand stays until the mark is removed.
        if reason == .markedImportant { return .important }
        guard isNew else { return .seen }
        return hasReturned || reason?.isExplicit == true ? .important : InboxGroup(category)
    }
}

/// The non-empty sections from top to bottom. The order inside a section stays.
public func groupInbox<Row>(_ rows: [Row], by group: (Row) -> InboxGroup) -> [(group: InboxGroup, rows: [Row])] {
    let groups = Dictionary(grouping: rows, by: group)
    return InboxGroup.allCases.compactMap { group in groups[group].map { (group, $0) } }
}
