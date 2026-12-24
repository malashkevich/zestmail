import Foundation
import GRDB
import ZestCore

// Invitations: what a message says about an event, next to what the calendar has.

/// The invitation, or the answer to one, that a message carries.
public struct MessageInvitation: Sendable, Equatable {
    public enum Standing: Sendable, Equatable {
        /// The calendar does not have the event: it has not been synchronized yet, or the event is gone.
        /// `CalendarEngine.fetchInvitedEvent(of:)` finds out which. Always so for an account without calendars.
        case notInCalendar
        /// The calendar has an older version than the message; `fetchInvitedEvent(of:)` brings the new one.
        case calendarIsBehind
        case current
        /// The calendar has a later version than the message.
        case outdated
        /// The calendar has the series, but this occurrence was cancelled or is no longer in it.
        case cancelled
    }

    public var method: ICalendar.Method
    /// The event as the message has it. For a series, its master; for an invitation to one occurrence, that occurrence.
    /// The account's own entry among the guests is marked with `isSelf`.
    public var event: RemoteEvent
    /// Other parts of the same series in the message: exceptions, further occurrences.
    public var otherEvents: [RemoteEvent]
    public var standing: Standing
    /// Where the event is; nil if it is in no calendar of the message's account.
    public var calendar: CalendarInfo?
    /// The event in the calendar, for the grid and for `CalendarEngine.respond`. For a series, the next occurrence. nil: the
    /// event is not in the calendar, or was cancelled there.
    public var occurrence: EventOccurrence?
    /// How the owner of the account has answered: by the calendar, otherwise by the message. nil: they are not a guest.
    public var myResponse: AttendeeResponse?
    /// For a reply or a counterproposal: who answered what. Empty otherwise.
    public var answers: [EventAttendee]

    /// `CalendarEngine.respond(to: occurrence, …)` makes sense: the owner is invited to an event that is in a calendar
    /// where it can be changed.
    public var canAnswer: Bool {
        (method == .request || method == .publish) && occurrence?.myResponse != nil && calendar?.canEdit == true
    }
}

extension Store {
    /// The invitation in a message; nil if there is none (see `MessageRow.hasInvitation`) or the body is not loaded yet.
    /// Works for any account. Reads one row for a message without an invitation; otherwise parses a few kilobytes of text
    /// and looks the event up by its UID. Reports anew when the calendar changes, so an answer shows up by itself.
    /// - Parameter zone: for `occurrence.start` and `end`, as in `occurrences(in:zone:)`.
    public func invitation(of message: MessageID, zone: TimeZone = .current) -> StoreQuery<MessageInvitation?> {
        let zoneName = zone.identifier
        return StoreQuery(reader: writer, regions: nil) { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT i.ics, m.account_id, a.email FROM invitation i JOIN message m ON m.id = i.message_id JOIN account a ON a.id = m.account_id
                WHERE i.message_id = ?
                """, arguments: [message]) else { return nil }
            let zone = TimeZone(identifier: zoneName) ?? .gmt
            guard let object = ICalendar(parsing: row["ics"], floatingZone: zone) else { return nil }
            let address = (row["email"] as String).lowercased()
            let events = object.events.map { event in
                var event = event
                for index in event.attendees.indices where event.attendees[index].email.lowercased() == address { event.attendees[index].isSelf = true }
                return event
            }
            guard let first = events.first(where: { $0.masterID == nil }) ?? events.first, let uid = first.iCalUID else { return nil }
            let related = events.filter { $0.iCalUID == uid }
            var invitation = MessageInvitation(
                method: object.method, event: first, otherEvents: related.filter { $0.id != first.id }, standing: .notInCalendar,
                myResponse: first.myResponse,
                answers: object.method == .reply || object.method == .counter ? related.reduce(into: []) { found, event in
                    for guest in event.attendees where !found.contains(where: { $0.email == guest.email }) { found.append(guest) }
                } : [])
            try Self.match(&invitation, uid: uid, account: row["account_id"], zone: zone, db)
            return invitation
        }
    }

    private static func match(_ invitation: inout MessageInvitation, uid: String, account: AccountID, zone: TimeZone, _ db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT e.calendar_id, COALESCE(e.master_remote_id, e.remote_id) AS root FROM calendar_event e JOIN calendar c ON c.id = e.calendar_id
            WHERE e.ical_uid = ? AND c.account_id = ? ORDER BY c.is_primary DESC, c.can_edit DESC, c.position, e.id LIMIT 1
            """, arguments: [uid, account]),
            let calendar = try Row.fetchOne(db, sql: calendarSQL + " WHERE c.id = ?", arguments: [row["calendar_id"] as Int64]) else { return }
        let place = SeriesPlace(calendar: row["calendar_id"], root: .init(row["root"] as String))
        let series = try visibleSeries(place, db)

        let found: RemoteEvent?
        if var key = invitation.event.originalStart {
            if case let .instant(date) = key, series.main?.time.isAllDay == true { key = .day(CalendarDay(date, in: zone)) }
            found = series.occurrence(at: key)
        } else {
            found = series.upcoming(after: Date(), zone: zone).first ?? series.main.flatMap {
                $0.recurrence.isEmpty ? $0 : series.occurrence(at: $0.time.key)
            } ?? series.events.last
        }
        let info = try Self.calendar(calendar)
        invitation.calendar = info
        let known = found?.sequence ?? series.main?.sequence, sent = invitation.event.sequence ?? 0
        if let known, known < sent {
            invitation.standing = .calendarIsBehind
        } else if found == nil || found?.status == .cancelled {
            invitation.standing = .cancelled
        } else {
            invitation.standing = known.map { $0 > sent } == true ? .outdated : .current
        }
        guard let found, found.status != .cancelled else { return }
        invitation.myResponse = found.myResponse ?? invitation.myResponse
        // An ordinary occurrence has no row of its own.
        let stored = series.events.contains { $0.id == found.id } ? found.id : place.root
        guard let id = try EventID.fetchOne(db, sql: "SELECT id FROM calendar_event WHERE calendar_id = ? AND remote_id = ?",
                                            arguments: [place.calendar, stored.rawValue]) else { return }
        let span = found.time.interval(in: zone)
        invitation.occurrence = EventOccurrence(
            id: occurrenceID(id, found.time), event: id, calendar: place.calendar, account: info.account, seriesID: place.root, title: found.title, location: found.location,
            time: found.time, start: span.start, end: span.end, isRecurring: found.masterID != nil, status: found.status,
            myResponse: found.myResponse, conferenceURL: found.conferenceURL, isTransparent: found.isTransparent,
            reminders: found.reminders?.minutes(default: info.defaultReminders, isAllDay: found.time.isAllDay) ?? [])
    }

    /// How many upcoming events wait for an answer from the owners of the accounts, in the visible calendars. A series
    /// counts once. Reports anew when a calendar changes, but not when an event passes: read it again from time to time.
    public func unansweredInvitationCount() -> StoreQuery<Int> {
        StoreQuery(reader: writer, regions: nil) { db in
            let now = Date()
            // A day of slack for all-day events, see `occurrences`.
            let rows = try Row.fetchAll(db, sql: """
                SELECT DISTINCT e.calendar_id, COALESCE(e.master_remote_id, e.remote_id) AS root, c.is_primary, a.email
                FROM calendar_event e JOIN calendar c ON c.id = e.calendar_id JOIN account a ON a.id = c.account_id
                WHERE e.my_response = 'needsAction' AND e.status <> 'cancelled' AND c.is_visible = 1 AND (e.end_at > ? OR e.recurrence_json IS NOT NULL)
                """, arguments: [now.databaseMillis - 86_400_000])
            return try rows.count { row in
                let series = try Self.visibleSeries(SeriesPlace(calendar: row["calendar_id"], root: .init(row["root"] as String)), db)
                let address = (row["email"] as String).lowercased(), isOwn: Bool = row["is_primary"]
                return series.upcoming(after: now, zone: .current).contains { event in
                    // In a colleague's shared calendar it is the colleague who has not answered.
                    event.attendees.contains { $0.isSelf && $0.response == .needsAction && (isOwn || $0.email.lowercased() == address) }
                }
            }
        }
    }

    // MARK: - For the engine

    static func insertInvitation(_ ics: String?, message: MessageID, _ db: Database) throws {
        try db.execute(sql: "UPDATE message SET has_invitation = ? WHERE id = ?", arguments: [ics != nil, message])
        try db.execute(sql: "DELETE FROM invitation WHERE message_id = ?", arguments: [message])
        if let ics { try db.execute(sql: "INSERT INTO invitation (message_id, ics) VALUES (?, ?)", arguments: [message, ics]) }
    }

    /// - Parameter ics: nil if the message turned out to have no iCalendar part.
    package func saveInvitation(_ ics: String?, message: MessageID, account: AccountID) async throws {
        try await write { db in
            // The message may have been deleted or loaded anew meanwhile.
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM message WHERE id = ? AND account_id = ? AND has_invitation IS NULL)",
                                    arguments: [message, account]) == true else { return }
            try Self.insertInvitation(ics, message: message, db)
        }
    }

    /// Loaded messages nobody has looked for an invitation in, newest first, and the files with their sources.
    package func unexaminedBodies(account: AccountID, limit: Int) async throws -> [(MessageID, URL)] {
        try await read { [self] db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, b.raw_path FROM message m JOIN body b ON b.message_id = m.id
                WHERE m.account_id = ? AND m.body_state = 'loaded' AND m.has_invitation IS NULL ORDER BY m.date DESC LIMIT ?
                """, arguments: [account, limit]).map { ($0["id"], filesDirectory.appending(path: $0["raw_path"] as String)) }
        }
    }

    /// The account's own calendar first.
    package func editableCalendars(of account: AccountID) async throws -> [CalendarSyncTarget] {
        try await read { db in
            try Row.fetchAll(db, sql: "SELECT id, remote_id FROM calendar WHERE account_id = ? AND can_edit = 1 ORDER BY is_primary DESC, position",
                             arguments: [account]).map { CalendarSyncTarget(id: $0["id"], remoteID: .init($0["remote_id"] as String), cursor: nil) }
        }
    }
}
