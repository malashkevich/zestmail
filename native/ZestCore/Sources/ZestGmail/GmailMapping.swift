import ZestCore
import Foundation

// Gmail API responses (https://developers.google.com/workspace/gmail/api/reference/rest) and their translation
// into normalized types. Gmail concepts go no further than this file.

struct GmailLabelList: Decodable, Sendable {
    var labels: [GmailLabel]?
}

struct GmailLabel: Decodable, Sendable, Equatable {
    var id: String
    var name: String
    /// "system" or "user".
    var type: String?
    var messagesTotal: Int?
    var messagesUnread: Int?
    var labelListVisibility: String?
}

struct GmailMessageList: Decodable, Sendable {
    struct Ref: Decodable, Sendable { var id: String; var threadId: String? }
    var messages: [Ref]?
    var nextPageToken: String?
}

/// threads.get with format=minimal; only the ids are read.
struct GmailThread: Decodable, Sendable {
    var messages: [GmailMessageList.Ref]?
}

struct GmailMessage: Decodable, Sendable {
    /// Everything except the message id is optional: one odd message must not fail a whole page.
    struct Header: Decodable, Sendable { var name: String?; var value: String? }
    struct Body: Decodable, Sendable { var attachmentId: String?; var size: Int? }
    struct Part: Decodable, Sendable {
        var mimeType: String?
        var filename: String?
        var headers: [Header]?
        var body: Body?
        var parts: [Part]?
    }

    var id: String
    var threadId: String?
    var labelIds: [String]?
    var snippet: String?
    /// Milliseconds since 1970, as a string (int64 is a string in Google's JSON).
    var internalDate: String?
    var sizeEstimate: Int?
    var payload: Part?
    /// Only with format=raw: the whole message in base64url.
    var raw: String?
}

struct GmailProfile: Decodable, Sendable {
    var emailAddress: String
    /// uint64 as a string, like every historyId.
    var historyId: String?
}

struct GmailHistoryList: Decodable, Sendable {
    struct Change: Decodable, Sendable { var message: GmailMessageList.Ref }
    /// We don't read the `messages` field: it repeats the others, and the documentation advises using those.
    struct Record: Decodable, Sendable {
        var id: String
        var messagesAdded: [Change]?
        var messagesDeleted: [Change]?
        var labelsAdded: [Change]?
        var labelsRemoved: [Change]?
    }
    var history: [Record]?
    var nextPageToken: String?
    var historyId: String?
}

struct GmailDraft: Decodable, Sendable {
    var id: String
    var message: GmailMessageList.Ref
}

struct GmailDraftList: Decodable, Sendable {
    var drafts: [GmailDraft]?
    var nextPageToken: String?
}

struct GmailErrorEnvelope: Decodable, Sendable {
    struct Detail: Decodable, Sendable { var reason: String?; var domain: String?; var message: String? }
    /// google.rpc.ErrorInfo: SERVICE_DISABLED, ACCESS_TOKEN_SCOPE_INSUFFICIENT, RATE_LIMIT_EXCEEDED…
    struct Info: Decodable, Sendable { var reason: String? }
    struct Body: Decodable, Sendable {
        var code: Int?
        var message: String?
        var status: String?
        var errors: [Detail]?
        var details: [Info]?
    }
    var error: Body?

    var isRateLimit: Bool {
        let reasons = Set((error?.errors ?? []).compactMap(\.reason))
        return !reasons.isDisjoint(with: ["rateLimitExceeded", "userRateLimitExceeded"])
            || error?.status == "RESOURCE_EXHAUSTED"
    }

    /// The user has not granted the permission the request needs.
    var lacksScope: Bool {
        let reasons = Set((error?.errors ?? []).compactMap(\.reason) + (error?.details ?? []).compactMap(\.reason))
        return !reasons.isDisjoint(with: ["insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT"])
    }

    /// When Gmail allows a retry. The documentation promises a "retry time" with 429 but does not say where; in
    /// practice it can be the text "… Retry after 2026-12-22T10:00:00.000Z" rather than a Retry-After header.
    func retryAfter(now: Date) -> TimeInterval? {
        guard let match = error?.message?.firstMatch(of: /(?i)retry after (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)/),
              let date = try? Date(String(match.1) + "Z", strategy: .iso8601) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}

enum GmailLabels {
    /// "All Mail" has no label in Gmail. We return a synthetic container with this id: it includes all messages
    /// except Trash and Junk, and its page is messages.list without labelIds.
    static let allMail = "ZEST_ALL_MAIL"

    static let roles: [String: MailboxRole] = [
        "INBOX": .inbox, "SENT": .sent, "DRAFT": .drafts, "TRASH": .trash,
        "SPAM": .junk, "STARRED": .flagged, allMail: .all,
    ]

    /// The order of system containers in the list.
    static let systemOrder = ["INBOX", "STARRED", "SENT", "DRAFT", allMail, "SPAM", "TRASH"]

    static let systemNames: [String: String] = [
        "INBOX": "Inbox", "STARRED": "Starred", "SENT": "Sent", "DRAFT": "Drafts",
        allMail: "All Mail", "SPAM": "Spam", "TRASH": "Trash",
    ]

    /// A system label without a role (UNREAD, IMPORTANT, CHAT, CATEGORY_*, superstars and so on): these are
    /// attributes, not containers. Ids of system labels are UPPERCASE_WITH_UNDERSCORES, custom ones look like
    /// Label_123.
    static func isHidden(_ id: String) -> Bool {
        if roles[id] != nil { return false }
        return id.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" } && id.contains(where: \.isLetter)
    }

    /// Containers for the interface. `counts` are labels.get responses by id (labels.list has no counters).
    static func mailboxes(from labels: [GmailLabel], counts: [String: GmailLabel]) -> [RemoteMailbox] {
        var system: [String: RemoteMailbox] = [:]
        var user: [GmailLabel] = []
        for label in labels {
            if let role = roles[label.id] {
                let counted = counts[label.id] ?? label
                system[label.id] = RemoteMailbox(
                    id: RemoteMailboxID(label.id), name: systemNames[label.id] ?? label.name, kind: .labels,
                    role: role, unreadCount: counted.messagesUnread, totalCount: counted.messagesTotal)
            } else if label.type == "user" || (label.type == nil && !isHidden(label.id)) {
                user.append(label)
            }
        }
        system[allMail] = RemoteMailbox(id: RemoteMailboxID(allMail), name: "All Mail", kind: .labels, role: .all)

        let ordered = systemOrder.compactMap { system[$0] }

        // Gmail nesting exists only in the name: "Projects/ZestMail". The parent is the label whose name is the
        // prefix.
        let idByName = Dictionary(user.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
        let nested = user
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { label -> RemoteMailbox in
                var parentID: RemoteMailboxID?
                var name = label.name
                if let slash = label.name.lastIndex(of: "/") {
                    let parentName = String(label.name[..<slash])
                    if let parent = idByName[parentName] {
                        parentID = RemoteMailboxID(parent)
                        name = String(label.name[label.name.index(after: slash)...])
                    }
                }
                let counted = counts[label.id] ?? label
                return RemoteMailbox(id: RemoteMailboxID(label.id), name: name, kind: .labels, role: nil,
                                     parentID: parentID, unreadCount: counted.messagesUnread,
                                     totalCount: counted.messagesTotal)
            }
        return ordered + nested
    }
}

enum GmailHeaderMapper {
    /// The headers we ask for with format=metadata.
    static let metadataHeaders = ["From", "To", "Cc", "Subject", "Date", "Message-ID", "In-Reply-To", "References",
                                  "Content-Type"] + ListHeaders.fields

    static func header(from message: GmailMessage) -> RemoteHeader {
        let labels = message.labelIds ?? []
        let mailboxes = self.mailboxes(for: labels).map { RemoteMailboxID($0) }

        // Header names are case-insensitive: Message-Id, Message-ID, MESSAGE-ID
        var values: [String: String] = [:]
        let fields = message.payload?.headers ?? []
        for header in fields {
            guard let name = header.name?.lowercased(), values[name] == nil else { continue }
            values[name] = header.value
        }

        let date = message.internalDate.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) }
            ?? Date(timeIntervalSince1970: 0)

        return RemoteHeader(
            id: RemoteMessageID(message.id),
            threadID: message.threadId.map { RemoteThreadID($0) },
            mailboxes: mailboxes,
            rfcMessageID: values["message-id"].flatMap { HeaderText.messageIDs($0).first },
            inReplyTo: values["in-reply-to"].flatMap { HeaderText.messageIDs($0).first },
            references: values["references"].map(HeaderText.messageIDs) ?? [],
            from: values["from"].map(AddressParser.parse) ?? [],
            to: values["to"].map(AddressParser.parse) ?? [],
            cc: values["cc"].map(AddressParser.parse) ?? [],
            subject: values["subject"].map(HeaderText.decode) ?? "",
            preview: HTMLEntities.decode(message.snippet ?? ""),
            date: date,
            size: message.sizeEstimate,
            isRead: !labels.contains("UNREAD"),
            isFlagged: labels.contains("STARRED"),
            // Gmail has no "answered" attribute
            isAnswered: false,
            isDraft: labels.contains("DRAFT"),
            hasAttachments: hasAttachments(message.payload, contentType: values["content-type"]),
            list: ListHeaders { name in fields.filter { $0.name?.caseInsensitiveCompare(name) == .orderedSame }.compactMap(\.value) })
    }

    /// The message's containers. A message in Trash or Junk keeps its labels, but Gmail does not show it in any
    /// of them (messages.list without includeSpamTrash), so we keep only Trash or Junk too, as the `trash`
    /// contract requires. A draft remains a draft there as well.
    static func mailboxes(for labels: [String]) -> [String] {
        if labels.contains("TRASH") || labels.contains("SPAM") {
            return labels.filter { ["TRASH", "SPAM", "DRAFT"].contains($0) }
        }
        return labels.filter { !GmailLabels.isHidden($0) } + [GmailLabels.allMail]
    }

    /// The documentation promises only the id, labels and headers with format=metadata. If parts did come, look
    /// for a file; otherwise guess by the root type: multipart/mixed almost always means an attachment, and a
    /// root that is a file (a scanner sent a bare PDF) is the attachment itself. payload.mimeType is not
    /// promised in metadata, so the Content-Type header is the fallback. Parsing the raw message on opening
    /// gives the exact value.
    static func hasAttachments(_ payload: GmailMessage.Part?, contentType: String? = nil) -> Bool {
        guard let payload else { return false }
        if let parts = payload.parts, !parts.isEmpty {
            return containsFile(payload)
        }
        if containsFile(payload) { return true }
        let declared = contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces)
        let type = (payload.mimeType.flatMap { $0.isEmpty ? nil : $0 } ?? declared ?? "").lowercased()
        return type == "multipart/mixed"
            || ["application/", "image/", "audio/", "video/"].contains(where: type.hasPrefix)
    }

    private static func containsFile(_ part: GmailMessage.Part) -> Bool {
        if let filename = part.filename, !filename.isEmpty { return true }
        if part.body?.attachmentId != nil { return true }
        return (part.parts ?? []).contains(where: containsFile)
    }
}
