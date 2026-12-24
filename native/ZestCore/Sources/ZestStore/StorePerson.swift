import Foundation
import GRDB
import ZestCore

// One person: the mail, files and meetings shared with them, and the user's note about them. A person is a set of
// addresses, see `AddressBook`. Everything is across all accounts and only from what is on this Mac.
//
// `message_person` has a row for every address of every message, so the messages of one person are found without looking at
// the others. Triggers keep it in step with the message.

/// The correspondence with a person in numbers. Trash, Junk and drafts don't count.
public struct PersonSummary: Hashable, Sendable {
    /// Conversations they take part in.
    public var conversationCount = 0
    /// Messages from them, and messages from the user with them among the recipients. A message that is in several
    /// mailboxes counts once.
    public var received = 0
    public var sent = 0
    /// Of those messages; nil if there are none.
    public var firstDate: Date?
    public var lastDate: Date?
    /// How long they usually take to answer the user, and the user them: the median. Only answers that name the message they
    /// answer count. nil: fewer than `leastReplies`, too little to call it usual.
    public var theirReplyTime: TimeInterval?
    public var ownReplyTime: TimeInterval?

    public static let leastReplies = 3
    public init() {}
}

/// A file that came from the person or went to them.
public struct PersonFile: Identifiable, Hashable, Sendable {
    public var attachment: StoredAttachment
    public var messageID: MessageID
    public var accountID: AccountID
    public var subject: String
    public var date: Date
    /// false: the user sent it to them.
    public var isReceived: Bool
    public var id: Int64 { attachment.id }
}

public struct PersonFiles: Hashable, Sendable {
    /// The latest first.
    public var files: [PersonFile] = []
    /// All that are on this Mac, not only those in `files`.
    public var count = 0
    /// Messages that seem to have files but are not downloaded: what is in them is not known yet.
    public var messagesNotDownloaded = 0
    public init() {}
}

public struct PersonMeetings: Hashable, Sendable {
    /// The nearest first; those going on now included.
    public var upcoming: [EventOccurrence] = []
    /// The latest first.
    public var past: [EventOccurrence] = []
    public var isEmpty: Bool { upcoming.isEmpty && past.isEmpty }
    public init() {}
}

extension Store {
    /// The latest conversations with a person in all accounts, newest first, one message of each. Trash, Junk and drafts
    /// don't count.
    public func conversations(with emails: [String], limit: Int = 10) -> StoreQuery<[PersonConversation]> {
        let keys = Self.keys(emails)
        return query { db in
            guard !keys.isEmpty else { return [] }
            // With MAX(), SQLite takes the other columns from the row that has the maximum.
            let latest = try MessageID.fetchAll(db, sql: """
                SELECT id FROM (
                    SELECT m.id, m.thread_id, MAX(m.date) AS last FROM message m
                    WHERE \(Self.withPerson(keys)) GROUP BY COALESCE(m.thread_id, -m.id))
                ORDER BY last DESC, id DESC LIMIT ?
                """, arguments: StatementArguments(keys) + [limit])
            var found: [MessageID: PersonConversation] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT m.account_id AS person_account, \(MessageRow.columns) FROM message m LEFT JOIN thread t ON t.id = m.thread_id
                WHERE m.id IN (\(databaseQuestionMarks(count: latest.count)))
                """, arguments: StatementArguments(latest)) {
                let message = try MessageRow(row: row)
                found[message.id] = PersonConversation(accountID: row["person_account"], row: message)
            }
            return latest.compactMap { found[$0] }
        }
    }

    public func summary(ofPerson emails: [String]) -> StoreQuery<PersonSummary> {
        let keys = Self.keys(emails)
        return query { db in
            guard !keys.isEmpty else { return PersonSummary() }
            var authors = try Authors(person: Set(keys), db)
            var summary = PersonSummary(), threads: Set<ThreadID> = [], seen: Set<String> = []
            /// By Message-ID.
            var received: [String: Int64] = [:], sent: [String: Int64] = [:]
            var answers: [(to: String, date: Int64, isReceived: Bool)] = []
            var first = Int64.max, last = Int64.min
            let rows = try Row.fetchCursor(db, sql: """
                SELECT m.id, m.thread_id, m.rfc_message_id, m.in_reply_to, m.date, m.from_json FROM message m WHERE \(Self.withPerson(keys))
                """, arguments: StatementArguments(keys))
            while let row = try rows.next() {
                let id: Int64 = row["id"], date: Int64 = row["date"], rfc: String? = row["rfc_message_id"]
                if let thread = row["thread_id"] as ThreadID? { threads.insert(thread) } else { summary.conversationCount += 1 }
                guard seen.insert(rfc ?? "#\(id)").inserted, let author = try authors.author(row["from_json"]) else { continue }
                let isReceived = author == .person
                if isReceived { summary.received += 1 } else { summary.sent += 1 }
                if let rfc { if isReceived { received[rfc] = date } else { sent[rfc] = date } }
                if let parent = row["in_reply_to"] as String? { answers.append((parent, date, isReceived)) }
                first = min(first, date); last = max(last, date)
            }
            summary.conversationCount += threads.count
            if first <= last { summary.firstDate = Date(databaseMillis: first); summary.lastDate = Date(databaseMillis: last) }
            func usual(_ isReceived: Bool) -> TimeInterval? {
                let asked = isReceived ? sent : received
                // The clocks of two people can disagree: an answer before the question says nothing.
                let times = answers.filter { $0.isReceived == isReceived }.compactMap { answer in
                    asked[answer.to].map { answer.date - $0 }.flatMap { $0 > 0 ? $0 : nil }
                }.sorted()
                guard times.count >= PersonSummary.leastReplies else { return nil }
                let middle = times.count / 2
                return Double(times.count.isMultiple(of: 2) ? (times[middle - 1] + times[middle]) / 2 : times[middle]) / 1000
            }
            summary.theirReplyTime = usual(true)
            summary.ownReplyTime = usual(false)
            return summary
        }
    }

    /// Files from the person and those the user sent to them. Images inside the text and invitations are not files here.
    public func files(withPerson emails: [String], limit: Int = 100) -> StoreQuery<PersonFiles> {
        let keys = Self.keys(emails), directory = filesDirectory
        return query { db in
            guard !keys.isEmpty else { return PersonFiles() }
            var authors = try Authors(person: Set(keys), db)
            var result = PersonFiles(), seen: Set<String> = []
            let rows = try Row.fetchCursor(db, sql: """
                SELECT m.account_id, m.subject, m.date, m.from_json, m.rfc_message_id, m.body_state, m.id AS message, a.*
                FROM message m LEFT JOIN attachment a ON a.message_id = m.id AND a.is_inline = 0
                    AND a.mime NOT IN ('text/calendar', 'application/ics')
                WHERE m.has_attachments = 1 AND \(Self.withPerson(keys)) ORDER BY m.date DESC, m.id DESC, a.id
                """, arguments: StatementArguments(keys))
            while let row = try rows.next() {
                guard let author = try authors.author(row["from_json"]) else { continue }
                let message: MessageID = row["message"], copy = (row["rfc_message_id"] as String?) ?? "#\(message.rawValue)"
                guard let part = row["part_id"] as String? else {
                    if row["body_state"] == BodyState.none.rawValue, seen.insert(copy).inserted { result.messagesNotDownloaded += 1 }
                    continue
                }
                guard seen.insert("\(copy)/\(part)").inserted else { continue }
                result.count += 1
                guard result.files.count < limit else { continue }
                result.files.append(PersonFile(
                    attachment: StoredAttachment(id: row["id"], partID: part, filename: row["filename"], mimeType: row["mime"], size: row["size"],
                                                 contentID: row["content_id"], isInline: false, fileURL: directory.appending(path: row["path"] as String)),
                    messageID: message, accountID: row["account_id"], subject: row["subject"], date: Date(databaseMillis: row["date"]),
                    isReceived: author == .person))
            }
            return result
        }
    }

    /// Events of the calendars on the grid with the person among the guests or as the organizer. A series gives several, each
    /// occurrence is a meeting; one meeting in several calendars comes once.
    /// - Parameter span: how far to look, both ways.
    public func meetings(withPerson emails: [String], now: Date = Date(), zone: TimeZone = .current, span: TimeInterval = 180 * 86_400,
                         limit: Int = 10) -> StoreQuery<PersonMeetings> {
        let keys = Self.keys(emails), zoneName = zone.identifier
        return query { db in
            guard !keys.isEmpty else { return PersonMeetings() }
            let zone = TimeZone(identifier: zoneName) ?? .gmt
            let window = DateInterval(start: now.addingTimeInterval(-span), end: now.addingTimeInterval(span))
            // The search in the text only narrows the rows down: an address can be a part of another one.
            let match = keys.map { _ in "instr(lower(e.attendees_json || COALESCE(e.organizer_json, '')), ?) > 0" }.joined(separator: " OR ")
            let slack: Int64 = 86_400_000
            let rows = try Row.fetchAll(db, sql: """
                \(Self.occurrenceSQL)
                WHERE c.is_visible = 1 AND e.status <> 'cancelled' AND e.start_at < ? AND (e.recurrence_json IS NOT NULL OR e.end_at > ?) AND (\(match))
                """, arguments: [window.end.databaseMillis + slack, window.start.databaseMillis - slack] + StatementArguments(keys))
            var found: [String: EventOccurrence] = [:]
            for row in rows {
                let attendees = try DatabaseJSON.decode([EventAttendee].self, from: row["attendees_json"]).map(\.email)
                let organizer = try (row["organizer_json"] as String?).map { try DatabaseJSON.decode(EmailAddress.self, from: $0).email }
                guard (attendees + [organizer].compactMap(\.self)).contains(where: { keys.contains(Self.addressKey($0)) }) else { continue }
                var replaced: Set<Int64> = [], lines: [String] = []
                if let json = row["recurrence_json"] as String? {
                    lines = try DatabaseJSON.decode([String].self, from: json)
                    replaced = try Int64.fetchSet(db, sql: """
                        SELECT original_start FROM calendar_event WHERE calendar_id = ? AND master_remote_id = ? AND original_start IS NOT NULL
                        """, arguments: [row["calendar_id"] as Int64, row["remote_id"] as String])
                }
                let times = Recurrence.occurrences(of: Self.time(row), lines: lines, overlapping: window, displayZone: zone)
                    .filter { !replaced.contains(Self.millis($0.key)) }
                for occurrence in try Self.occurrences(row, at: times, zone: zone) {
                    let place = (row["ical_uid"] as String?).map { "\($0)/\(occurrence.start.databaseMillis)" } ?? occurrence.id
                    if found[place] == nil { found[place] = occurrence }
                }
            }
            var meetings = PersonMeetings()
            meetings.upcoming = Array(found.values.filter { $0.end > now }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }.prefix(limit))
            meetings.past = Array(found.values.filter { $0.end <= now }.sorted { ($0.start, $0.id) > ($1.start, $1.id) }.prefix(limit))
            return meetings
        }
    }

    // MARK: - The note

    /// The user's note about somebody who is not a contact; a contact has its own. It never leaves this Mac and is the same
    /// in all accounts. Empty if there is none.
    public func note(aboutPerson emails: [String]) -> StoreQuery<String> {
        let keys = Self.keys(emails)
        return query { db in try Self.note(about: keys, db) }
    }

    public func setNote(_ note: String, aboutPerson emails: [String]) async throws {
        let keys = Self.keys(emails)
        guard let first = keys.first else { return }
        try await write { db in
            try Self.takeNote(about: keys, db)
            guard !note.allSatisfy(\.isWhitespace) else { return }
            try db.execute(sql: "INSERT INTO person_note (email, note, updated_at) VALUES (?, ?, ?)", arguments: [first, note, Date().databaseMillis])
        }
    }

    private static func note(about keys: [String], _ db: Database) throws -> String {
        try String.fetchAll(db, sql: "SELECT note FROM person_note WHERE email IN (\(databaseQuestionMarks(count: keys.count))) ORDER BY id",
                            arguments: StatementArguments(keys)).joined(separator: "\n\n")
    }

    /// Removes the note and returns it.
    @discardableResult
    static func takeNote(about emails: [String], _ db: Database) throws -> String {
        let keys = keys(emails), note = try note(about: keys, db)
        if !note.isEmpty {
            try db.execute(sql: "DELETE FROM person_note WHERE email IN (\(databaseQuestionMarks(count: keys.count)))", arguments: StatementArguments(keys))
        }
        return note
    }

    // MARK: - Parts of the queries

    /// Without empty and repeated ones, in the same order.
    private static func keys(_ emails: [String]) -> [String] {
        var seen: Set<String> = [""]
        return emails.map(addressKey).filter { seen.insert($0).inserted }
    }

    /// Takes the keys as arguments.
    private static func withPerson(_ keys: [String]) -> String {
        """
        m.id IN (SELECT message_id FROM message_person WHERE email IN (\(databaseQuestionMarks(count: keys.count))))
            AND m.detached_at IS NULL AND m.is_draft = 0
            AND m.id NOT IN (SELECT mm.message_id FROM mailbox b JOIN message_mailbox mm ON mm.mailbox_id = b.id
                             WHERE b.role IN ('trash', 'junk'))
        """
    }

    /// Who wrote a message: the person, the user, or somebody else (nil).
    private struct Authors {
        enum Author { case person, user }
        let person: Set<String>
        private let own: Set<String>
        /// The same authors repeat in thousands of messages.
        private var known: [String: Author?] = [:]

        init(person: Set<String>, _ db: Database) throws {
            self.person = person
            var own: Set<String> = []
            for row in try Row.fetchAll(db, sql: "SELECT id, email FROM account") {
                own.formUnion(try Store.aliases(of: row["id"], in: db))
                own.insert(Store.addressKey(row["email"]))
            }
            self.own = own
        }

        mutating func author(_ json: String) throws -> Author? {
            if let known = known[json] { return known }
            let authors = try DatabaseJSON.decode([EmailAddress].self, from: json).map { Store.addressKey($0.email) }
            let author: Author? = authors.contains(where: person.contains) ? .person : authors.contains(where: own.contains) ? .user : nil
            known[json] = .some(author)
            return author
        }
    }
}
