import Foundation
import ZestCore

/// An in-memory word index, the reference behaviour for the FTS5 version.
///
/// One instance is one account: mailbox isolation comes for free, and signing out is deleting the instance.
/// Query words are looked up as beginnings of words in the subject, preview, participants and body, and all of
/// them must be found in the message.
public struct MailIndex: Sendable {
    public static let defaultLimit = 20_000
    /// How long an entry is considered fresh: a week.
    public static let defaultMaxAge: TimeInterval = 7 * 24 * 60 * 60

    private struct Entry: Sendable {
        var indexedAt: Date
        /// Without the body: only headers are given out.
        var message: SearchableMessage
        var bodyWords: [String]
    }

    private let limit: Int
    private let resultLimit: Int
    private let maxAge: TimeInterval

    // Replacing a message takes a new slot, the old one stays empty until compaction: this way it need not be
    // removed from all lists.
    private var entries: [Entry?] = []
    private var slots: [RemoteMessageID: Int] = [:]
    private var words = PostingList()
    private var people: [String: [Int32]] = [:]

    public init(limit: Int = defaultLimit, resultLimit: Int = 500, maxAge: TimeInterval = defaultMaxAge) {
        self.limit = limit; self.resultLimit = resultLimit; self.maxAge = maxAge
    }

    public var count: Int { slots.count }

    /// Adds or replaces messages. If `bodyText == nil`, the words of a previously loaded body are kept; an
    /// empty string erases them.
    public mutating func index(_ messages: [SearchableMessage], now: Date = Date()) {
        guard !messages.isEmpty else { return }
        let versions = MailboxVersions(messages)
        for (id, slot) in slots {
            guard let entry = entries[slot] else { continue }
            if now.timeIntervalSince(entry.indexedAt) >= maxAge || (!versions.isEmpty && versions.isStale(entry.message)) {
                drop(id)
            }
        }
        for message in messages where !versions.isStale(message) { insert(message, now: now) }
        words.sortVocabulary()

        let excess = slots.count - limit
        if excess > 0 {
            let oldest = slots.map { (id: $0.key, at: entries[$0.value]?.indexedAt ?? .distantPast) }
                .sorted { ($0.at, $0.id.rawValue) < ($1.at, $1.id.rawValue) }
            for item in oldest.prefix(excess) { drop(item.id) }
        }
        compactIfNeeded()
    }

    public mutating func remove(_ ids: some Sequence<RemoteMessageID>) {
        for id in ids { drop(id) }
        compactIfNeeded()
    }

    /// Messages newest first, at most `resultLimit`. Without conditions, simply the most recent ones.
    /// `participant` is an exact address in any role.
    public func search(terms: [String], participant: String? = nil, now: Date = Date()) -> [SearchableMessage] {
        let prefixes = Set(SearchText.tokens(terms.joined(separator: " ")))
        // A query of punctuation only is not the same as an empty one.
        if !terms.isEmpty, prefixes.isEmpty { return [] }

        var hits: SlotSet?
        func narrow(_ set: SlotSet) { if hits == nil { hits = set } else { hits!.formIntersection(set) } }
        for prefix in prefixes { narrow(words.slots(startingWith: prefix, capacity: entries.count)) }
        if let participant, !participant.isEmpty {
            narrow(SlotSet(people[SearchText.addressKey(participant)] ?? [], capacity: entries.count))
        }

        var found: [(slot: Int, date: Date)] = []
        if let hits {
            hits.forEach { slot in if let entry = entries[slot] { found.append((slot, entry.message.date)) } }
        } else {
            found = slots.values.compactMap { slot in entries[slot].map { (slot, $0.message.date) } }
        }
        return found
            .sorted { a, b in
                a.date != b.date ? a.date > b.date
                    : entries[a.slot]!.message.id.rawValue < entries[b.slot]!.message.id.rawValue
            }
            .prefix(resultLimit)
            .compactMap { entries[$0.slot] }
            .filter { now.timeIntervalSince($0.indexedAt) < maxAge }
            .map(\.message)
    }

    private mutating func insert(_ message: SearchableMessage, now: Date) {
        let previous = slots[message.id].flatMap { entries[$0] }
        var row = message
        row.bodyText = nil
        let bodyWords: [String]
        if let body = message.bodyText {
            var seen = Set<String>()
            let unique = SearchText.tokens(SearchText.truncate(body, toUTF16Length: 128_000)).filter { seen.insert($0).inserted }
            bodyWords = Array(unique.prefix(2048))
        } else {
            // A different message may now have the same id; then the old body does not belong to it.
            bodyWords = previous.flatMap { $0.message.rfcMessageID == message.rfcMessageID ? $0.bodyWords : nil } ?? []
        }
        drop(message.id)

        let slot = Int32(entries.count)
        entries.append(Entry(indexedAt: now, message: row, bodyWords: bodyWords))
        slots[message.id] = Int(slot)
        let headers = [row.subject, row.preview] + row.participants.flatMap { [$0.name ?? "", $0.email] }
        for word in Set(SearchText.tokens(headers.joined(separator: " "))).union(bodyWords) { words.add(word, slot: slot) }
        for key in Set(row.participants.map { SearchText.addressKey($0.email) }) { people[key, default: []].append(slot) }
    }

    private mutating func drop(_ id: RemoteMessageID) {
        if let slot = slots.removeValue(forKey: id) { entries[slot] = nil }
    }

    /// There are more empty slots than live ones: time to rebuild the lists.
    private mutating func compactIfNeeded() {
        guard entries.count > 1024, entries.count > slots.count * 2 else { return }
        var renumbered = [Int32](repeating: -1, count: entries.count)
        var kept: [Entry?] = []
        for (slot, entry) in entries.enumerated() {
            guard let entry else { continue }
            renumbered[slot] = Int32(kept.count)
            slots[entry.message.id] = kept.count
            kept.append(entry)
        }
        entries = kept
        words.renumber(renumbered)
        people = people.compactMapValues { renumber($0, renumbered) }
    }
}

private func renumber(_ slots: [Int32], _ map: [Int32]) -> [Int32]? {
    let kept = slots.compactMap { map[Int($0)] >= 0 ? map[Int($0)] : nil }
    return kept.isEmpty ? nil : kept
}

/// Words and the slots they occur in. The dictionary is sorted by UTF-8 bytes, so words with a common beginning
/// are adjacent.
private struct PostingList: Sendable {
    private var lists: [String: [Int32]] = [:]
    private var vocabulary: [String] = []
    private var added: [String] = []

    mutating func add(_ word: String, slot: Int32) {
        if lists[word] == nil { added.append(word) }
        lists[word, default: []].append(slot)
    }

    mutating func sortVocabulary() {
        guard !added.isEmpty else { return }
        added.sort(by: Self.precedes)
        var merged: [String] = []
        merged.reserveCapacity(vocabulary.count + added.count)
        var old = vocabulary[...], new = added[...]
        while let a = old.first, let b = new.first {
            if Self.precedes(b, a) { merged.append(b); new.removeFirst() } else { merged.append(a); old.removeFirst() }
        }
        vocabulary = merged + old + new
        added = []
    }

    func slots(startingWith prefix: String, capacity: Int) -> SlotSet {
        var low = 0, high = vocabulary.count
        while low < high {
            let middle = (low + high) / 2
            if Self.precedes(vocabulary[middle], prefix) { low = middle + 1 } else { high = middle }
        }
        var result = SlotSet(capacity: capacity)
        while low < vocabulary.count, vocabulary[low].hasScalarPrefix(prefix) {
            for slot in lists[vocabulary[low]] ?? [] { result.insert(Int(slot)) }
            low += 1
        }
        return result
    }

    mutating func renumber(_ map: [Int32]) {
        lists = lists.compactMapValues { ZestSearch.renumber($0, map) }
        vocabulary = vocabulary.filter { lists[$0] != nil }
    }

    /// `String` comparison takes canonical equivalence into account and is inconsistent with scalar prefixes.
    private static func precedes(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }
}

/// A set of slots as a bitmask: union and intersection of lists for 50,000 messages take microseconds.
private struct SlotSet {
    private var bits: [UInt64]

    init(capacity: Int) { bits = [UInt64](repeating: 0, count: (capacity + 63) / 64) }
    init(_ slots: [Int32], capacity: Int) {
        self.init(capacity: capacity)
        for slot in slots { insert(Int(slot)) }
    }

    mutating func insert(_ slot: Int) { bits[slot >> 6] |= 1 << UInt64(slot & 63) }
    mutating func formIntersection(_ other: SlotSet) { for index in bits.indices { bits[index] &= other.bits[index] } }

    func forEach(_ body: (Int) -> Void) {
        for (index, word) in bits.enumerated() {
            var rest = word
            while rest != 0 {
                body(index << 6 + rest.trailingZeroBitCount)
                rest &= rest - 1
            }
        }
    }
}
