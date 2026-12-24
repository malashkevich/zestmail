import Foundation
import GRDB
import ZestCore

// Calendars and events. Unlike mail, the interface reads them across all accounts at once.

/// A calendar as the interface shows it.
public struct CalendarInfo: Hashable, Sendable, Identifiable {
    public var id: CalendarID
    public var account: AccountID
    /// Names the calendar on the server. Together with `accountEmail` it outlives the database: see `CalendarReference`.
    public var remoteID: RemoteCalendarID
    /// The address of the account, to group calendars under it.
    public var accountEmail: String
    public var name: String
    /// `#rrggbb`: the user's choice, otherwise the server's. nil: the interface picks one.
    public var colorHex: String?
    public var isPrimary: Bool
    public var canEdit: Bool
    public var isVisible: Bool
    /// When to remind of events with `EventReminders.calendarDefault`: minutes before the start.
    public var defaultReminders: [Int]
}

/// One event on the grid: a single event or one occurrence of a series.
public struct EventOccurrence: Hashable, Sendable, Identifiable {
    /// Stable while the occurrence keeps its event and start.
    public var id: String
    /// The row the occurrence comes from: the master for an ordinary occurrence of a series.
    public var event: EventID
    public var calendar: CalendarID
    public var account: AccountID
    /// The single event or the series on the server. Unlike `event`, it is the same for an occurrence before and after
    /// it has been changed on its own.
    public var seriesID: RemoteEventID
    public var title: String
    public var location: String?
    public var time: EventTime
    /// The span in the zone the query was made for.
    public var start: Date
    public var end: Date
    public var isAllDay: Bool { time.isAllDay }
    public var isRecurring: Bool
    public var status: EventStatus
    /// nil: the owner is not a guest of this event.
    public var myResponse: AttendeeResponse?
    public var conferenceURL: String?
    public var isTransparent: Bool
    /// When to remind of it: minutes before the start, the calendar's defaults already taken into account.
    public var reminders: [Int]
}

/// Everything about one event, for its card.
public struct EventDetails: Hashable, Sendable, Identifiable {
    public var id: EventID
    public var calendar: CalendarInfo
    public var title: String
    public var location: String?
    public var notes: String?
    public var time: EventTime
    /// `RRULE` lines of the series this event is or belongs to; empty for a single event.
    public var recurrence: [String]
    public var organizer: EmailAddress?
    public var attendees: [EventAttendee]
    public var conferenceURL: String?
    public var webURL: String?
    public var isTransparent: Bool
    /// The event's own setting; `calendar.defaultReminders` says what the default means. nil: not known, nothing reminds of
    /// the event.
    public var reminders: EventReminders?
    /// One occurrence of a series that was changed on its own.
    public var isException: Bool
    /// For an exception: the start the occurrence had in its series before it was changed.
    public var originalStart: OccurrenceKey?
    /// The owner of the calendar organizes the event, so everything about it can be changed. Otherwise only the owner's
    /// answer and what is private to their copy can. Says nothing about a read-only calendar: see `calendar.canEdit`.
    public var isOrganizedHere: Bool
    /// The series this event is or belongs to; its `recurrence` is what "all events" repeats by. nil for a single event
    /// and for an invitation to one occurrence of a series that is not in the calendar: "all events" makes no sense then.
    public var series: Series?

    public struct Series: Hashable, Sendable {
        /// The time of the first occurrence.
        public var time: EventTime
        /// `RRULE`, `EXDATE` and `RDATE` lines.
        public var recurrence: [String]
    }
}

/// A calendar the engine has to read.
package struct CalendarSyncTarget: Sendable, Equatable {
    package var id: CalendarID
    package var remoteID: RemoteCalendarID
    package var cursor: SyncCursor?
}

// MARK: - Reading

extension Store {
    /// All calendars of all accounts: by account, the account's own calendar first.
    public func calendars() -> StoreQuery<[CalendarInfo]> {
        StoreQuery(reader: writer, regions: nil) { db in
            try Row.fetchAll(db, sql: Self.calendarSQL + " ORDER BY a.id, c.is_primary DESC, c.position, c.id").map(Self.calendar)
        }
    }

    /// What is on the grid in `window`: events of the visible calendars with series expanded, by start.
    /// - Parameter zone: the zone of the person looking; all-day events run from its midnight.
    public func occurrences(in window: DateInterval, zone: TimeZone) -> StoreQuery<[EventOccurrence]> {
        let zoneName = zone.identifier
        return StoreQuery(reader: writer, regions: nil) { db in
            let zone = TimeZone(identifier: zoneName) ?? .gmt
            // An all-day event is stored as UTC midnights: a day of slack covers every zone.
            let slack: Int64 = 86_400_000
            let rows = try Row.fetchAll(db, sql: """
                \(Self.occurrenceSQL)
                WHERE c.is_visible = 1 AND (
                    (e.recurrence_json IS NOT NULL AND e.start_at < :to)
                    OR e.master_remote_id IS NOT NULL
                    OR (e.start_at < :to AND e.end_at > :from))
                """, arguments: ["from": window.start.databaseMillis - slack, "to": window.end.databaseMillis + slack])

            // Occurrences that an exception replaces or cancels.
            var replaced: [String: Set<Int64>] = [:]
            for row in rows {
                guard let master = row["master_remote_id"] as String?, let original = row["original_start"] as Int64? else { continue }
                replaced["\(row["calendar_id"] as Int64)/\(master)", default: []].insert(original)
            }

            var found: [EventOccurrence] = []
            for row in rows {
                let time = Self.time(row)
                let isCancelled = row["status"] == EventStatus.cancelled.rawValue
                let lines = try (row["recurrence_json"] as String?).map { try DatabaseJSON.decode([String].self, from: $0) }
                let times: [EventTime]
                if let lines {
                    let skipped = replaced["\(row["calendar_id"] as Int64)/\(row["remote_id"] as String)"] ?? []
                    times = Recurrence.occurrences(of: time, lines: lines, overlapping: window, displayZone: zone)
                        .filter { !skipped.contains(Self.millis($0.key)) }
                } else if !isCancelled {
                    times = Recurrence.occurrences(of: time, lines: [], overlapping: window, displayZone: zone)
                } else {
                    times = []
                }
                found += try Self.occurrences(row, at: times, zone: zone)
            }
            return found.sorted { ($0.start, $0.end, $0.title, $0.id) < ($1.start, $1.end, $1.title, $1.id) }
        }
    }

    /// nil: the event is gone.
    public func eventDetails(_ id: EventID) -> StoreQuery<EventDetails?> {
        StoreQuery(reader: writer, regions: nil) { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM calendar_event WHERE id = ?", arguments: [id]),
                  let calendarRow = try Row.fetchOne(db, sql: Self.calendarSQL + " WHERE c.id = ?", arguments: [row["calendar_id"] as Int64])
            else { return nil }
            var lines = try (row["recurrence_json"] as String?).map { try DatabaseJSON.decode([String].self, from: $0) } ?? []
            var series = lines.isEmpty ? nil : EventDetails.Series(time: Self.time(row), recurrence: lines)
            let masterID = row["master_remote_id"] as String?
            var isAllDaySeries: Bool = row["is_all_day"]
            // An exception repeats the way its series does.
            if let masterID, let master = try Row.fetchOne(db, sql: "SELECT * FROM calendar_event WHERE calendar_id = ? AND remote_id = ?",
                                                           arguments: [row["calendar_id"] as Int64, masterID]),
               let json = master["recurrence_json"] as String? {
                lines = try DatabaseJSON.decode([String].self, from: json)
                series = EventDetails.Series(time: Self.time(master), recurrence: lines)
                isAllDaySeries = master["is_all_day"]
            }
            let organizer = try (row["organizer_json"] as String?).map { try DatabaseJSON.decode(EmailAddress.self, from: $0) }
            let attendees = try DatabaseJSON.decode([EventAttendee].self, from: row["attendees_json"])
            let owner = CalendarOwner(account: calendarRow["account_id"], email: calendarRow["account_email"], calendar: calendarRow["remote_id"])
            return EventDetails(
                id: id, calendar: try Self.calendar(calendarRow), title: row["title"], location: row["location"], notes: row["notes"],
                time: Self.time(row), recurrence: lines,
                organizer: organizer, attendees: attendees,
                conferenceURL: row["conference_url"], webURL: row["web_url"], isTransparent: row["is_transparent"],
                reminders: try Self.reminders(row), isException: masterID != nil,
                originalStart: (row["original_start"] as Int64?).map { Self.key($0, isAllDay: isAllDaySeries) },
                isOrganizedHere: owner.organized(organizer, attendees), series: series)
        }
    }

    static let calendarSQL = """
        SELECT c.*, a.email AS account_email FROM calendar c JOIN account a ON a.id = c.account_id
        """

    /// The rows `occurrences(_:at:zone:)` takes.
    static let occurrenceSQL = """
        SELECT e.*, c.account_id, c.default_reminders_json FROM calendar_event e JOIN calendar c ON c.id = e.calendar_id
        """

    /// Occurrences of the event in `row` at the given times.
    static func occurrences(_ row: Row, at times: [EventTime], zone: TimeZone) throws -> [EventOccurrence] {
        guard !times.isEmpty else { return [] }
        let master = row["master_remote_id"] as String?
        let reminders = try reminders(row), defaults = try DatabaseJSON.decode([Int].self, from: row["default_reminders_json"])
        return times.map { time in
            let span = time.interval(in: zone)
            return EventOccurrence(
                id: occurrenceID(row["id"], time), event: row["id"], calendar: row["calendar_id"], account: row["account_id"],
                seriesID: .init(master ?? row["remote_id"]), title: row["title"], location: row["location"], time: time,
                start: span.start, end: span.end, isRecurring: master != nil || (row["recurrence_json"] as String?) != nil,
                status: EventStatus(rawValue: row["status"]) ?? .confirmed,
                myResponse: (row["my_response"] as String?).flatMap(AttendeeResponse.init),
                conferenceURL: row["conference_url"], isTransparent: row["is_transparent"],
                reminders: reminders?.minutes(default: defaults, isAllDay: time.isAllDay) ?? [])
        }
    }

    static func occurrenceID(_ event: EventID, _ time: EventTime) -> EventOccurrence.ID { "\(event.rawValue):\(millis(time.key))" }

    static func reminders(_ row: Row) throws -> EventReminders? {
        try (row["reminders_json"] as String?).map { try DatabaseJSON.decode(EventReminders.self, from: $0) }
    }

    static func calendar(_ row: Row) throws -> CalendarInfo {
        CalendarInfo(id: row["id"], account: row["account_id"], remoteID: .init(row["remote_id"] as String), accountEmail: row["account_email"], name: row["name"],
                     colorHex: (row["custom_color"] as String?) ?? row["color"], isPrimary: row["is_primary"],
                     canEdit: row["can_edit"], isVisible: row["is_visible"],
                     defaultReminders: try DatabaseJSON.decode([Int].self, from: row["default_reminders_json"]))
    }

    static func time(_ row: Row) -> EventTime {
        let start = Date(databaseMillis: row["start_at"]), end = Date(databaseMillis: row["end_at"])
        if row["is_all_day"] as Bool { return .allDay(start: CalendarDay(start, in: .gmt), end: CalendarDay(end, in: .gmt)) }
        return .timed(start: start, end: end, timeZone: row["time_zone"])
    }

    /// The occurrence `original_start` names. The series decides whether by a day or by a moment.
    static func key(_ millis: Int64, isAllDay: Bool) -> OccurrenceKey {
        let date = Date(databaseMillis: millis)
        return isAllDay ? .day(CalendarDay(date, in: .gmt)) : .instant(date)
    }

    /// The form of `original_start`.
    static func millis(_ key: OccurrenceKey) -> Int64 {
        switch key {
        case let .day(day): day.start(in: .gmt).databaseMillis
        case let .instant(date): date.databaseMillis
        }
    }
}

// MARK: - The user's settings

extension Store {
    /// Shows or hides the calendar's events. Local: other devices are not affected.
    public func setCalendarVisible(_ id: CalendarID, _ isVisible: Bool) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE calendar SET is_visible = ? WHERE id = ?", arguments: [isVisible, id])
        }
    }

    /// - Parameter colorHex: `#rrggbb`; nil returns the server's color.
    public func setCalendarColor(_ id: CalendarID, _ colorHex: String?) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE calendar SET custom_color = ? WHERE id = ?", arguments: [colorHex, id])
        }
    }
}

// MARK: - Writing, for the engine

extension Store {
    /// Replaces the account's list of calendars. A calendar that stays keeps its events, cursor and the user's
    /// settings; one that is gone takes its events with it; a new one starts visible if the server shows it.
    package func saveCalendars(_ calendars: [RemoteCalendar], account: AccountID) async throws {
        try await write { [self] db in
            let kept = calendars.map(\.id.rawValue)
            let marks = databaseQuestionMarks(count: kept.count)
            try db.execute(sql: "DELETE FROM calendar WHERE account_id = ?" + (kept.isEmpty ? "" : " AND remote_id NOT IN (\(marks))"),
                           arguments: StatementArguments([account]) + StatementArguments(kept))
            try refuseOrphanedWrites(db)
            for (position, calendar) in calendars.enumerated() {
                try db.execute(sql: """
                    INSERT INTO calendar (account_id, remote_id, name, color, is_primary, can_edit, is_visible, time_zone, position,
                        default_reminders_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (account_id, remote_id) DO UPDATE SET
                        name = excluded.name, color = excluded.color, is_primary = excluded.is_primary,
                        can_edit = excluded.can_edit, time_zone = excluded.time_zone, position = excluded.position,
                        default_reminders_json = excluded.default_reminders_json
                    """, arguments: [account, calendar.id.rawValue, calendar.name, calendar.colorHex, calendar.isPrimary,
                                     calendar.canEdit, calendar.isSelected || calendar.isPrimary, calendar.timeZone, position,
                                     try DatabaseJSON.encode(calendar.defaultReminders)])
            }
        }
    }

    package func calendarsToSync(of account: AccountID) async throws -> [CalendarSyncTarget] {
        try await read { db in
            try Row.fetchAll(db, sql: "SELECT id, remote_id, cursor FROM calendar WHERE account_id = ? ORDER BY is_primary DESC, position",
                             arguments: [account]).map {
                CalendarSyncTarget(id: $0["id"], remoteID: .init($0["remote_id"] as String),
                                   cursor: ($0["cursor"] as Data?).map(SyncCursor.init(rawValue:)))
            }
        }
    }

    /// Writes a batch of changes and its cursor. Events with unconfirmed writes keep showing them: for those the
    /// batch only updates what is known about the server.
    /// - Parameter replacing: the batch is the whole calendar (a first load or a reload): what is not in it goes.
    package func apply(_ changes: CalendarChanges, to calendar: CalendarID, replacing: Bool) async throws {
        try await write { db in
            try Self.merge(changes.upserts, removals: changes.removals, to: calendar, replacing: replacing, db)
            try db.execute(sql: "UPDATE calendar SET cursor = ? WHERE id = ?", arguments: [changes.nextCursor.rawValue, calendar])
        }
    }

    /// Writes events that were asked for one by one: the calendar's cursor stays where it is.
    package func apply(fetched events: [RemoteEvent], to calendar: CalendarID) async throws {
        try await write { db in try Self.merge(events, removals: [], to: calendar, replacing: false, db) }
    }

    private static func merge(_ upserts: [RemoteEvent], removals: [RemoteEventID], to calendar: CalendarID, replacing: Bool, _ db: Database) throws {
        let states = try Self.serverStates(in: calendar, db)
        var pending = states
        if replacing {
            // Row by row: an event that stays keeps its local id.
            let kept = Set(upserts.map(\.id.rawValue))
            for row in try Row.fetchAll(db, sql: "SELECT id, remote_id, master_remote_id FROM calendar_event WHERE calendar_id = ?",
                                        arguments: [calendar]) {
                let id: String = row["remote_id"]
                let root = (row["master_remote_id"] as String?) ?? id
                guard !kept.contains(id), states[RemoteEventID(root)] == nil else { continue }
                try db.execute(sql: "DELETE FROM calendar_event WHERE id = ?", arguments: [row["id"] as Int64])
            }
            pending = pending.mapValues { _ in EventSeries() }
        }
        for id in removals {
            if let root = pending.first(where: { $0.key == id || $0.value.events.contains { $0.id == id } })?.key {
                pending[root]?.remove(id)
            } else {
                // A deleted series takes its exceptions with it.
                try db.execute(sql: "DELETE FROM calendar_event WHERE calendar_id = ? AND (remote_id = ? OR master_remote_id = ?)",
                               arguments: [calendar, id.rawValue, id.rawValue])
            }
        }
        for event in upserts {
            let root = event.masterID ?? event.id
            if pending[root] != nil { pending[root]?.upsert(event) } else { try Self.save(event, in: calendar, db) }
        }
        for (root, series) in pending where series != states[root] {
            let place = SeriesPlace(calendar: calendar, root: root)
            try Self.saveServerState(series, at: place, db)
            try Self.recompute(place, db)
        }
    }

    static func save(_ event: RemoteEvent, in calendar: CalendarID, _ db: Database) throws {
        if let master = event.masterID, let original = event.originalStart,
           let row = try Row.fetchOne(db, sql: """
               SELECT id, remote_id FROM calendar_event WHERE calendar_id = ? AND master_remote_id = ? AND original_start = ? AND remote_id != ?
               """, arguments: [calendar, master.rawValue, Self.millis(original), event.id.rawValue]) {
            // The server has named an exception made here: the row stays, only its remote id changes.
            try db.execute(sql: "DELETE FROM calendar_event WHERE calendar_id = ? AND remote_id = ?", arguments: [calendar, event.id.rawValue])
            try db.execute(sql: "UPDATE calendar_event SET remote_id = ? WHERE id = ?", arguments: [event.id.rawValue, row["id"] as Int64])
        }
        let isAllDay = event.time.isAllDay
        let span = event.time.interval(in: .gmt)
        let zone: String? = if case let .timed(_, _, zone) = event.time { zone } else { nil }
        try db.execute(sql: """
            INSERT INTO calendar_event (calendar_id, remote_id, title, location, notes, is_all_day, start_at, end_at,
                time_zone, recurrence_json, master_remote_id, original_start, status, my_response, organizer_json,
                attendees_json, conference_url, web_url, is_transparent, updated_at, provider_data, ical_uid, sequence, reminders_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (calendar_id, remote_id) DO UPDATE SET
                title = excluded.title, location = excluded.location, notes = excluded.notes,
                is_all_day = excluded.is_all_day, start_at = excluded.start_at, end_at = excluded.end_at,
                time_zone = excluded.time_zone, recurrence_json = excluded.recurrence_json,
                master_remote_id = excluded.master_remote_id, original_start = excluded.original_start,
                status = excluded.status, my_response = excluded.my_response, organizer_json = excluded.organizer_json,
                attendees_json = excluded.attendees_json, conference_url = excluded.conference_url,
                web_url = excluded.web_url, is_transparent = excluded.is_transparent, updated_at = excluded.updated_at,
                provider_data = excluded.provider_data, ical_uid = excluded.ical_uid, sequence = excluded.sequence,
                reminders_json = excluded.reminders_json
            """, arguments: [
                calendar, event.id.rawValue, event.title, event.location, event.notes, isAllDay,
                span.start.databaseMillis, span.end.databaseMillis, zone,
                event.recurrence.isEmpty ? nil : try DatabaseJSON.encode(event.recurrence),
                event.masterID?.rawValue, event.originalStart.map(Self.millis), event.status.rawValue,
                event.myResponse?.rawValue, try event.organizer.map(DatabaseJSON.encode),
                try DatabaseJSON.encode(event.attendees), event.conferenceURL, event.webURL, event.isTransparent,
                event.updatedAt?.databaseMillis, event.providerData, event.iCalUID, event.sequence,
                try event.reminders.map(DatabaseJSON.encode),
            ])
    }

    /// Forgets the cursors of the account's calendars: the next synchronization reads them from scratch.
    package func resetCalendarCursors(of account: AccountID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE calendar SET cursor = NULL WHERE account_id = ?", arguments: [account])
        }
    }
}
