import Foundation

/// The messages of one thread that are in the shown list: one row on the screen.
public struct ListConversation: Identifiable, Hashable, Sendable {
    public enum ID: Hashable, Sendable {
        case thread(ThreadID), message(MessageID)
    }
    public var id: ID
    /// Newest first, never empty.
    public var messages: [MessageRow]

    /// The newest message with the marks of all of them: unread or flagged if any of them is.
    public var row: MessageRow {
        var row = messages[0]
        row.isRead = messages.allSatisfy(\.isRead)
        row.isFlagged = messages.contains(where: \.isFlagged)
        row.hasAttachments = messages.contains(where: \.hasAttachments)
        row.hasInvitation = messages.contains(where: \.hasInvitation)
        return row
    }

    /// Groups rows that go newest first. A conversation stands where its newest message is.
    /// - Parameter byThread: false gives every message a row of its own.
    public static func group(_ rows: [MessageRow], byThread: Bool = true) -> [ListConversation] {
        var result: [ListConversation] = [], positions: [ThreadID: Int] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            guard byThread, let thread = row.threadID else {
                result.append(ListConversation(id: .message(row.id), messages: [row]))
                continue
            }
            if let position = positions[thread] {
                result[position].messages.append(row)
            } else {
                positions[thread] = result.count
                result.append(ListConversation(id: .thread(thread), messages: [row]))
            }
        }
        return result
    }
}
