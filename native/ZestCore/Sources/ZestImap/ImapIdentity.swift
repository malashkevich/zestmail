import Foundation
import ZestCore

/// `folder:uidvalidity:uid`. A UID is unique only inside a folder and while its UIDVALIDITY lasts, so a move gives
/// the message a new id; the engine recognizes it by Message-ID.
struct ImapMessageKey: Hashable, Sendable {
    var folder: String
    var validity: UInt32
    var uid: Int

    var id: RemoteMessageID { RemoteMessageID("\(folder):\(validity):\(uid)") }

    init(folder: String, validity: UInt32, uid: Int) { self.folder = folder; self.validity = validity; self.uid = uid }

    /// nil if the id is not ours. The folder name itself can contain colons.
    init?(_ id: RemoteMessageID) {
        let parts = id.rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 3, let uid = Int(parts[parts.count - 1]), uid > 0, uid <= UInt32.max,
              let validity = UInt32(parts[parts.count - 2]) else { return nil }
        self.init(folder: parts.dropLast(2).joined(separator: ":"), validity: validity, uid: uid)
    }
}

/// Where the synchronization of a folder stands. What is stored depends on what the server offers:
/// - QRESYNC: only the checkpoint, the server itself reports what vanished and changed;
/// - CONDSTORE: also the known UIDs, because it does not report deletions;
/// - neither: also the flags, they are compared with the server's.
struct FolderCursor: Codable, Equatable, Sendable {
    var version = 1
    var folder: String
    /// 0: the folder did not exist on the server yet.
    var validity: UInt32
    var modSeq: UInt64?
    var uids: IndexSet?
    var unseen: IndexSet?
    var flagged: IndexSet?
    var answered: IndexSet?
    /// Changed messages that did not fit in the previous batches.
    var pending = IndexSet()

    init(folder: String, validity: UInt32) { self.folder = folder; self.validity = validity }

    private enum CodingKeys: String, CodingKey { case version = "v", folder, validity, modSeq, uids, unseen, flagged, answered, pending }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        guard version == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values, debugDescription: "unknown version")
        }
        folder = try values.decode(String.self, forKey: .folder)
        validity = try values.decode(UInt32.self, forKey: .validity)
        modSeq = try values.decodeIfPresent(UInt64.self, forKey: .modSeq)
        func set(_ key: CodingKeys) throws -> IndexSet? {
            guard let text = try values.decodeIfPresent(String.self, forKey: key) else { return nil }
            guard let set = IndexSet(uidSet: text) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "not a UID set")
            }
            return set
        }
        uids = try set(.uids); unseen = try set(.unseen); flagged = try set(.flagged); answered = try set(.answered)
        pending = try set(.pending) ?? IndexSet()
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(folder, forKey: .folder)
        try values.encode(validity, forKey: .validity)
        try values.encodeIfPresent(modSeq, forKey: .modSeq)
        try values.encodeIfPresent(uids?.uidSet, forKey: .uids)
        try values.encodeIfPresent(unseen?.uidSet, forKey: .unseen)
        try values.encodeIfPresent(flagged?.uidSet, forKey: .flagged)
        try values.encodeIfPresent(answered?.uidSet, forKey: .answered)
        if !pending.isEmpty { try values.encode(pending.uidSet, forKey: .pending) }
    }

    init?(_ cursor: SyncCursor) {
        guard let decoded = try? JSONDecoder().decode(Self.self, from: cursor.rawValue) else { return nil }
        self = decoded
    }

    var syncCursor: SyncCursor {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Strings and numbers only: encoding cannot fail
        return SyncCursor(rawValue: (try? encoder.encode(self)) ?? Data())
    }
}

/// The last message of a page: the next page starts after it, whatever has arrived since.
struct FolderPosition: Equatable, Sendable {
    var validity: UInt32
    var entry: FolderIndex.Entry

    init(validity: UInt32, entry: FolderIndex.Entry) { self.validity = validity; self.entry = entry }

    init?(_ token: PageToken) {
        let parts = token.rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let validity = UInt32(parts[0]), let seconds = Int(parts[1]), let uid = Int(parts[2]) else { return nil }
        self.init(validity: validity, entry: .init(uid: uid, seconds: seconds))
    }

    var token: PageToken { PageToken("\(validity):\(entry.seconds):\(entry.uid)") }
}

/// The order of a folder's messages: by date, not by UID, because a message moved into the folder gets a new UID
/// but keeps its date.
struct FolderIndex: Sendable, Equatable {
    struct Entry: Hashable, Sendable {
        var uid: Int
        var seconds: Int
        /// Newest first.
        static func precedes(_ a: Entry, _ b: Entry) -> Bool { (a.seconds, a.uid) > (b.seconds, b.uid) }
    }

    var validity: UInt32
    private(set) var uids = IndexSet()
    /// Newest first.
    private(set) var entries: [Entry] = []

    init(validity: UInt32) { self.validity = validity }

    mutating func update(present: IndexSet, added: [ImapArrival]) {
        let known = uids.intersection(present)
        if known.count != uids.count { entries.removeAll { !present.contains($0.uid) } }
        entries += added.filter { present.contains($0.uid) && !known.contains($0.uid) }
            .map { Entry(uid: $0.uid, seconds: Int(ImapMapping.date(sent: $0.sent, received: $0.received).timeIntervalSince1970)) }
        entries.sort(by: Entry.precedes)
        uids = IndexSet(entries.map(\.uid))
    }

    func entries(after position: Entry?, limit: Int) -> ArraySlice<Entry> {
        guard let position else { return entries.prefix(limit) }
        // The first one strictly after the position; the message at the position may be gone already
        var low = 0, high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if Entry.precedes(position, entries[middle]) { high = middle } else { low = middle + 1 }
        }
        return entries[low...].prefix(limit)
    }
}

extension IndexSet {
    /// "1:3,5"
    var uidSet: String {
        rangeView.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound):\($0.upperBound - 1)" }.joined(separator: ",")
    }

    init?(uidSet: String) {
        self.init()
        for part in uidSet.split(separator: ",") {
            let bounds = part.split(separator: ":").map { Int($0) }
            guard (1...2).contains(bounds.count), let first = bounds[0], let last = bounds[bounds.count - 1],
                  first > 0, last >= first, last <= Int(UInt32.max) else { return nil }
            insert(integersIn: first...last)
        }
    }

    /// The `count` highest ones.
    func highest(_ count: Int) -> IndexSet { IndexSet(reversed().prefix(count)) }

    func chunked(_ size: Int) -> [IndexSet] {
        var chunks: [IndexSet] = [], rest = self
        while !rest.isEmpty {
            let chunk = rest.highest(size)
            chunks.append(chunk)
            rest.subtract(chunk)
        }
        return chunks
    }
}
