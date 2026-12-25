import Foundation

// Normalized types in which a backend talks to the rest of the app. Identifiers are opaque: above the backend
// they are stored and passed back but never parsed.

public struct RemoteMailboxID: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct RemoteMessageID: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct RemoteThreadID: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct PageToken: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct SyncCursor: Hashable, Sendable, Codable, RawRepresentable {
    public let rawValue: Data
    public init(rawValue: Data) { self.rawValue = rawValue }
}

public enum ContainerKind: String, Sendable, Codable {
    /// A message can have many containers (Gmail).
    case labels
    /// A message is in exactly one container (IMAP).
    case folders
}

public enum MailboxRole: String, Sendable, Codable, CaseIterable {
    case inbox, sent, drafts, trash, archive, junk, flagged, all
}

public struct RemoteMailbox: Hashable, Sendable, Identifiable {
    public var id: RemoteMailboxID
    public var name: String
    public var kind: ContainerKind
    /// nil means a custom container.
    public var role: MailboxRole?
    public var parentID: RemoteMailboxID?
    public var unreadCount: Int?
    public var totalCount: Int?

    public init(id: RemoteMailboxID, name: String, kind: ContainerKind, role: MailboxRole? = nil,
                parentID: RemoteMailboxID? = nil, unreadCount: Int? = nil, totalCount: Int? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.role = role
        self.parentID = parentID; self.unreadCount = unreadCount; self.totalCount = totalCount
    }
}

public struct EmailAddress: Hashable, Sendable, Codable {
    public var name: String?
    public var email: String
    public init(name: String? = nil, email: String) { self.name = name; self.email = email }
    /// The name, or the address if there is none.
    public var displayName: String { (name?.isEmpty == false ? name : nil) ?? email }
}

extension EmailAddress {
    /// Whether it looks like an address a message can be sent to. ASCII only: addresses with other letters need
    /// SMTPUTF8, which not all servers support.
    public var isValid: Bool {
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, email.utf8.count <= 254,
              email.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F && !#"<>()[],;:\""#.utf8.contains($0) }) else { return false }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") }
    }

    /// `Name <address>`, `"Last, First" <address>` or just an address. The address is not validated, see
    /// `isValid`.
    public init(parsing text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix(">"), let open = text.lastIndex(of: "<") {
            let name = text[..<open].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
            let email = text[text.index(after: open)...].dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
            self.init(name: name.isEmpty ? nil : name, email: email)
        } else {
            self.init(email: text)
        }
    }

    /// A list separated by commas, semicolons or new lines. Separators inside quotes and brackets don't count.
    public static func parseList(_ text: String) -> [EmailAddress] {
        var items: [String] = [""]
        var inQuotes = false, inAngles = false
        for character in text {
            switch character {
            case "\"": inQuotes.toggle()
            case "<" where !inQuotes: inAngles = true
            case ">" where !inQuotes: inAngles = false
            default: break
            }
            if !inQuotes, !inAngles, character == "," || character == ";" || character.isNewline {
                items.append("")
            } else {
                items[items.count - 1].append(character)
            }
        }
        return items.map { EmailAddress(parsing: $0) }.filter { !$0.email.isEmpty }
    }
}

/// A message header for the list: without the body.
public struct RemoteHeader: Hashable, Sendable, Identifiable {
    public var id: RemoteMessageID
    public var threadID: RemoteThreadID?
    public var mailboxes: [RemoteMailboxID]
    /// Message-ID, In-Reply-To and References are without angle brackets.
    public var rfcMessageID: String?
    public var inReplyTo: String?
    public var references: [String]
    public var from: [EmailAddress]
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var subject: String
    public var preview: String
    public var date: Date
    public var size: Int?
    public var isRead: Bool
    public var isFlagged: Bool
    public var isAnswered: Bool
    public var isDraft: Bool
    public var hasAttachments: Bool
    /// nil: the backend did not ask. See `MailBackend.fetchListHeaders`.
    public var list: ListHeaders?

    public init(id: RemoteMessageID, threadID: RemoteThreadID? = nil, mailboxes: [RemoteMailboxID] = [],
                rfcMessageID: String? = nil, inReplyTo: String? = nil, references: [String] = [],
                from: [EmailAddress] = [], to: [EmailAddress] = [], cc: [EmailAddress] = [],
                subject: String = "", preview: String = "", date: Date, size: Int? = nil,
                isRead: Bool = true, isFlagged: Bool = false, isAnswered: Bool = false,
                isDraft: Bool = false, hasAttachments: Bool = false, list: ListHeaders? = nil) {
        self.id = id; self.threadID = threadID; self.mailboxes = mailboxes
        self.rfcMessageID = rfcMessageID; self.inReplyTo = inReplyTo; self.references = references
        self.from = from; self.to = to; self.cc = cc
        self.subject = subject; self.preview = preview; self.date = date; self.size = size
        self.isRead = isRead; self.isFlagged = isFlagged; self.isAnswered = isAnswered
        self.isDraft = isDraft; self.hasAttachments = hasAttachments; self.list = list
    }
}

/// A person and a summary of the correspondence with them. The database computes it, search uses it: the
/// modules don't depend on each other.
public struct Correspondent: Hashable, Sendable {
    /// The name comes from the most recent message that has one.
    public var address: EmailAddress
    /// Messages from them.
    public var received: Int
    /// Messages to them personally (not in copy).
    public var sent: Int
    public var lastSent: Date?
    public var lastSeen: Date?

    public init(address: EmailAddress, received: Int = 0, sent: Int = 0, lastSent: Date? = nil, lastSeen: Date? = nil) {
        self.address = address; self.received = received; self.sent = sent
        self.lastSent = lastSent; self.lastSeen = lastSeen
    }
}

public struct HeaderPage: Sendable {
    public var headers: [RemoteHeader]
    /// nil means there are no more messages.
    public var nextToken: PageToken?
    public init(headers: [RemoteHeader], nextToken: PageToken? = nil) {
        self.headers = headers; self.nextToken = nextToken
    }
}
