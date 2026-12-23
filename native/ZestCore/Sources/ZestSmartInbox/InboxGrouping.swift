import Foundation
import ZestCore

public enum InboxGroup: String, Sendable, Hashable, Codable, CaseIterable {
    case important, other
}

public struct InboxHeading: Sendable, Hashable {
    public var group: InboxGroup
    public var count: Int
    public var isCollapsed: Bool
    public init(group: InboxGroup, count: Int, isCollapsed: Bool) {
        self.group = group; self.count = count; self.isCollapsed = isCollapsed
    }
}

public struct GroupedInbox<Message> {
    public enum Item {
        case heading(InboxHeading)
        case message(Message)
    }

    /// Everything the list draws: headers of non-empty sections and messages of the expanded ones.
    public var items: [Item]
    /// Only the visible messages: the keyboard moves through them and the next one after a deletion is chosen
    /// from them.
    public var rows: [Message]
}

extension GroupedInbox: Sendable where Message: Sendable {}
extension GroupedInbox: Equatable where Message: Equatable {}
extension GroupedInbox.Item: Sendable where Message: Sendable {}
extension GroupedInbox.Item: Equatable where Message: Equatable {}

/// Splits the list into "Important" and "Other", keeping the order of messages within a section.
public func groupInbox<Message: InboxClassifiable>(_ messages: [Message], classifier: InboxClassifier,
                                                   collapsed: Set<InboxGroup> = []) -> GroupedInbox<Message> {
    let groups = Dictionary(grouping: messages) { classifier.classify($0).group }
    var result = GroupedInbox<Message>(items: [], rows: [])
    for group in InboxGroup.allCases {
        guard let list = groups[group] else { continue }
        let isCollapsed = collapsed.contains(group)
        result.items.append(.heading(InboxHeading(group: group, count: list.count, isCollapsed: isCollapsed)))
        if !isCollapsed {
            result.items += list.map { .message($0) }
            result.rows += list
        }
    }
    return result
}
