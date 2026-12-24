import Foundation
import GRDB
import ZestCore

// Finding events by text, and one event by its id.

extension Store {
    /// Events that contain every word of `text` in the title, the place, the notes, or the names and addresses of the
    /// people. Case and diacritics do not matter, in any alphabet, and a word may be a part of a longer one.
    ///
    /// A series comes once, as its next matching occurrence, or the last one if it is over. The upcoming events (those
    /// going on now included) go first, by start; then the past ones, the most recent first.
    ///
    /// There is no index: a calendar has thousands of events, not hundreds of thousands. Still, wait for a pause in typing.
    /// - Parameters:
    ///   - accounts: nil means all.
    ///   - includingHidden: also look in the calendars that are not shown on the grid.
    ///   - zone: for `start` and `end`, as in `occurrences(in:zone:)`.
    public func searchEvents(_ text: String, in accounts: [AccountID]? = nil, includingHidden: Bool = false, now: Date = Date(),
                             zone: TimeZone = .current, limit: Int = 50) -> StoreQuery<[EventOccurrence]> {
        let normalize = normalizeText, zoneName = zone.identifier
        let words = Self.folded(text, normalize).split(whereSeparator: \.isWhitespace).map(String.init)
        return StoreQuery(reader: writer, regions: nil) { db in
            guard !words.isEmpty, limit > 0, accounts?.isEmpty != true else { return [] }
            let zone = TimeZone(identifier: zoneName) ?? .gmt
            var condition = "e.status <> 'cancelled'"
            var arguments = StatementArguments()
            if !includingHidden { condition += " AND c.is_visible = 1" }
            if let accounts {
                condition += " AND c.account_id IN (\(databaseQuestionMarks(count: accounts.count)))"
                arguments += StatementArguments(accounts)
            }
            /// Every matching occurrence that can be the nearest of its series.
            var series: [SeriesPlace: [EventOccurrence]] = [:]
            var matching: [Row] = []
            let rows = try Row.fetchCursor(db, sql: "\(Self.occurrenceSQL) WHERE \(condition)", arguments: arguments)
            while let row = try rows.next() {
                let haystack = Self.folded(try Self.searchText(row), normalize)
                if words.allSatisfy({ haystack.contains($0) }) { matching.append(row.copy()) }
            }
            for row in matching {
                let time = Self.time(row), root = (row["master_remote_id"] as String?) ?? row["remote_id"]
                let place = SeriesPlace(calendar: row["calendar_id"], root: .init(root))
                let times = try (row["recurrence_json"] as String?).map { json in
                    let replaced = try Int64.fetchSet(db, sql: """
                        SELECT original_start FROM calendar_event WHERE calendar_id = ? AND master_remote_id = ? AND original_start IS NOT NULL
                        """, arguments: [place.calendar, root])
                    return Self.nearest(of: time, lines: try DatabaseJSON.decode([String].self, from: json), to: now, zone: zone) {
                        !replaced.contains(Self.millis($0.key))
                    }
                } ?? [time]
                series[place, default: []] += try Self.occurrences(row, at: times, zone: zone)
            }
            let found = series.values.compactMap { occurrences in
                occurrences.filter { $0.end > now }.min { ($0.start, $0.id) < ($1.start, $1.id) }
                    ?? occurrences.max { ($0.start, $0.id) < ($1.start, $1.id) }
            }
            let ahead = found.filter { $0.end > now }.sorted { ($0.start, $0.title, $0.id) < ($1.start, $1.title, $1.id) }
            let past = found.filter { $0.end <= now }.sorted { ($1.start, $0.title, $0.id) < ($0.start, $1.title, $1.id) }
            return Array((ahead + past).prefix(limit))
        }
    }

    /// The occurrence with this id as it is now: for a notification clicked later. An occurrence that has been changed on
    /// its own since is found by its place in the series. nil: it is gone.
    public func occurrence(_ id: EventOccurrence.ID, zone: TimeZone = .current) -> StoreQuery<EventOccurrence?> {
        let zoneName = zone.identifier
        let parts = id.split(separator: ":", omittingEmptySubsequences: false).map { Int64($0) }
        return StoreQuery(reader: writer, regions: nil) { db in
            guard parts.count == 2, let event = parts[0], let start = parts[1],
                  let row = try Row.fetchOne(db, sql: "\(Self.occurrenceSQL) WHERE e.id = ?", arguments: [event]) else { return nil }
            let zone = TimeZone(identifier: zoneName) ?? .gmt
            let time = Self.time(row)
            guard let json = row["recurrence_json"] as String? else {
                return row["status"] == EventStatus.cancelled.rawValue ? nil : try Self.occurrences(row, at: [time], zone: zone).first
            }
            if let exception = try Row.fetchOne(db, sql: """
                \(Self.occurrenceSQL) WHERE e.calendar_id = ? AND e.master_remote_id = ? AND e.original_start = ?
                """, arguments: [row["calendar_id"] as Int64, row["remote_id"] as String, start]) {
                return exception["status"] == EventStatus.cancelled.rawValue ? nil
                    : try Self.occurrences(exception, at: [Self.time(exception)], zone: zone).first
            }
            // Two days around cover the midnight of any zone.
            let around = DateInterval(start: Date(databaseMillis: start - 86_400_000), duration: 2 * 86_400)
            let times = Recurrence.occurrences(of: time, lines: try DatabaseJSON.decode([String].self, from: json), overlapping: around, displayZone: zone)
            return try Self.occurrences(row, at: times.filter { Self.millis($0.key) == start }, zone: zone).first
        }
    }

    /// The first occurrence that is not over and the last one that is, as far as there are any.
    private static func nearest(of time: EventTime, lines: [String], to now: Date, zone: TimeZone, where isValid: (EventTime) -> Bool) -> [EventTime] {
        func occurrences(_ from: Date, _ to: Date) -> [EventTime] {
            guard from < to else { return [] }
            return Recurrence.occurrences(of: time, lines: lines, overlapping: DateInterval(start: from, end: to), displayZone: zone).filter(isValid)
        }
        // A short span first: a daily series has thousands of occurrences in the long one.
        let day: TimeInterval = 86_400, first = time.interval(in: zone).start, base = max(now, first)
        for span in [40, 800, 3700] {
            if let next = occurrences(base, base + TimeInterval(span) * day).first(where: { $0.interval(in: zone).end > now }) { return [next] }
        }
        for from in [now - 40 * day, now - 800 * day, first] {
            if let last = occurrences(max(from, first), now).last(where: { $0.interval(in: zone).end <= now }) { return [last] }
        }
        return []
    }

    // MARK: - Text

    private static func searchText(_ row: Row) throws -> String {
        var parts = [row["title"] as String]
        if let location = row["location"] as String? { parts.append(location) }
        if let notes = row["notes"] as String? { parts.append(withoutTags(notes)) }
        if let json = row["organizer_json"] as String? {
            let organizer = try DatabaseJSON.decode(EmailAddress.self, from: json)
            parts += [organizer.name, organizer.email].compactMap { $0 }
        }
        for guest in try DatabaseJSON.decode([EventAttendee].self, from: row["attendees_json"]) { parts += [guest.name, guest.email].compactMap { $0 } }
        return parts.joined(separator: "\n")
    }

    /// The store's normalizer may leave the diacritics to the full-text index, which has no part in this.
    static func folded(_ text: String, _ normalize: TextNormalizer) -> String {
        let text = normalize(text)
        return text.utf8.allSatisfy { $0 < 0x80 } ? text.lowercased() : text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Notes can be HTML, and nobody looks for "href".
    static func withoutTags(_ text: String) -> String {
        guard text.contains("<") || text.contains("&") else { return text }
        var result = "", rest = text[...]
        while let open = rest.firstIndex(of: "<") {
            result += rest[..<open]
            let inside = rest[rest.index(after: open)...]
            if let first = inside.first, first.isLetter || first == "/" || first == "!", let close = inside.firstIndex(of: ">") {
                // Words on both sides of a line break are two words, those around a piece in bold can be one.
                let name = inside.drop { $0 == "/" }.prefix { $0.isLetter }.lowercased()
                if !["b", "i", "u", "em", "strong", "span", "a"].contains(name) { result += " " }
                rest = inside[inside.index(after: close)...]
            } else {
                result += "<"
                rest = inside
            }
        }
        result += rest
        for (entity, character) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result
    }
}

extension [CalendarInfo] {
    /// Where a new event goes: the calendar chosen in the settings if it is still there and can be changed, otherwise the
    /// account's own one, otherwise any that can be changed. nil: there is none.
    /// - Parameter account: the account on the screen, if there is one; its calendars are preferred when none is chosen.
    public func forNewEvents(_ preferences: CalendarPreferences, account: AccountID? = nil) -> CalendarInfo? {
        let editable = filter(\.canEdit)
        if let chosen = preferences.defaultCalendar, let calendar = editable.first(where: { $0.reference == chosen }) { return calendar }
        let own = editable.filter { $0.account == account }
        return own.first(where: \.isPrimary) ?? own.first ?? editable.first(where: \.isPrimary) ?? editable.first
    }
}

extension CalendarInfo {
    /// For `CalendarPreferences.defaultCalendar`.
    public var reference: CalendarReference { CalendarReference(accountEmail: accountEmail, calendar: remoteID) }
}
