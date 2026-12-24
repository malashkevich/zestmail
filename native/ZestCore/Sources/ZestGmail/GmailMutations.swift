import ZestAuth
import ZestCore
import Foundation

extension GmailBackend {
    /// The limit of messages.batchModify.
    static let maxBatchSize = 1000

    /// All label changes go through messages.batchModify (50 quota units per 1000 messages).
    ///
    /// Trash goes through messages.trash, one message at a time (20 units): it is the documented "move to Trash", and it
    /// reports a missing message separately. That is about 300 messages per minute, too slow for a large selection, so
    /// from `bulkTrashSize` on the TRASH label is set with batchModify: the documentation lists it among the labels that
    /// can be applied by hand. If Gmail refuses, the messages go one by one.
    public func apply(_ mutation: Mutation) async throws {
        switch mutation {
        case .setRead(let ids, let isRead):
            try await modify(ids, add: isRead ? [] : ["UNREAD"], remove: isRead ? ["UNREAD"] : [])
        case .setFlagged(let ids, let isFlagged):
            try await modify(ids, add: isFlagged ? ["STARRED"] : [], remove: isFlagged ? [] : ["STARRED"])
        case .archive(let ids):
            try await modify(ids, remove: ["INBOX"])
        case .trash(let ids):
            try await trash(ids)
        case .move(let ids, let target):
            try await move(ids, to: try Self.modifiableLabel(target))
        case .addToMailbox(let ids, let target):
            let label = try Self.modifiableLabel(target)
            // Trash and Junk are a place, not an attribute: a message cannot also stay in Inbox
            if label == "TRASH" || label == "SPAM" {
                try await move(ids, to: label)
            } else {
                try await modify(ids, add: [label])
            }
        case .removeFromMailbox(let ids, let source):
            try await modify(ids, remove: [try Self.modifiableLabel(source)])
        case .relabel(let ids, let added, let removed):
            let add = try added.map(Self.modifiableLabel), remove = try removed.map(Self.modifiableLabel)
            guard !add.isEmpty || !remove.isEmpty else { return }
            try await modify(ids, add: add, remove: remove)
        case .deletePermanently:
            // messages.delete and batchDelete need full access to the mailbox (https://mail.google.com/). The app asks
            // only for gmail.modify, which does not allow deletion that bypasses Trash.
            throw Self.unsupported("Gmail doesn't let this app delete messages permanently")
        }
    }

    private func move(_ ids: [RemoteMessageID], to label: String) async throws {
        switch label {
        case "TRASH":
            try await trash(ids)
        case "SPAM":
            try await modify(ids, add: ["SPAM"], remove: ["INBOX", "TRASH"])
        default:
            // Remove SPAM and TRASH so that a move OUT of Trash or Junk really gets the message out; other
            // messages don't have these labels, and removing them changes nothing.
            let remove = label == "INBOX" ? ["SPAM", "TRASH"] : ["INBOX", "SPAM", "TRASH"]
            try await modify(ids, add: [label], remove: remove)
        }
    }

    /// How many messages are worth trashing in one request.
    static let bulkTrashSize = 50

    private func trash(_ ids: [RemoteMessageID]) async throws {
        if ids.count >= Self.bulkTrashSize {
            do { return try await modify(ids, add: ["TRASH"], remove: ["INBOX", "SPAM"]) } catch BackendError.server(400, _) {
                GmailLog.event("batchModify refused TRASH for \(ids.count) messages, trashing one by one")
            }
        }
        _ = try await concurrentMap(Self.unique(ids)) { id in
            try await self.skippingMissing {
                _ = try await self.send(GmailRequest(method: "POST", path: "messages/\(URLEncoding.escape(id))/trash",
                                                     cost: GmailCost.trash, interactive: true))
            }
        }
    }

    private func modify(_ ids: [RemoteMessageID], add: [String] = [], remove: [String] = []) async throws {
        let ids = Self.unique(ids)
        for start in stride(from: 0, to: ids.count, by: Self.maxBatchSize) {
            let chunk = Array(ids[start..<min(start + Self.maxBatchSize, ids.count)])
            do {
                // The response is empty
                _ = try await send(GmailRequest(
                    method: "POST", path: "messages/batchModify",
                    body: try Self.json(GmailModifyBody(ids: chunk, addLabelIds: add, removeLabelIds: remove)),
                    cost: GmailCost.batchModify, interactive: true))
            } catch BackendError.notFound {
                GmailLog.event("batchModify → 404 for \(chunk.count) messages, modifying one by one")
                // The documentation does not say what batchModify does with missing messages. If it rejects the
                // whole batch, go one by one and skip only the missing ones.
                let body = try Self.json(GmailModifyBody(ids: nil, addLabelIds: add, removeLabelIds: remove))
                _ = try await concurrentMap(chunk) { id in
                    try await self.skippingMissing {
                        _ = try await self.send(GmailRequest(
                            method: "POST", path: "messages/\(URLEncoding.escape(id))/modify", body: body,
                            cost: GmailCost.modify, interactive: true))
                    }
                }
            }
        }
    }

    private func skippingMissing(_ operation: () async throws -> Void) async throws {
        do { try await operation() } catch BackendError.notFound {}
    }

    /// A label that can be added and removed. Only Gmail itself sets SENT and DRAFT, "All Mail" is not a label,
    /// hidden labels are not exposed.
    static func modifiableLabel(_ mailbox: RemoteMailboxID) throws -> String {
        let id = mailbox.rawValue
        if id == GmailLabels.allMail {
            throw unsupported("All Mail is not a label: messages can't be added to it or removed from it")
        }
        if id == "SENT" || id == "DRAFT" || GmailLabels.isHidden(id) {
            throw unsupported("Gmail doesn't allow changing the \(id) label")
        }
        return id
    }

    private static func unique(_ ids: [RemoteMessageID]) -> [String] {
        var seen = Set<String>()
        return ids.map(\.rawValue).filter { seen.insert($0).inserted }
    }
}

struct GmailModifyBody: Encodable, Sendable {
    /// nil for messages.modify, where the id is in the path.
    var ids: [String]?
    var addLabelIds: [String]
    var removeLabelIds: [String]
}
