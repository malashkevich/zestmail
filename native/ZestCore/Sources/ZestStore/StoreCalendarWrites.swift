import Foundation
import GRDB
import ZestCore

// The queue of calendar writes. What is on the grid always equals "the server's state + unconfirmed writes": a
// synchronization cannot undo a write that has not been sent, and a refused write disappears without asking the
// server. The states are kept per series, because a write to a master changes its exceptions too.

/// What undoes one edit. Opaque: pass it to `CalendarEngine.undo`. Lives as long as the app runs.
public struct CalendarUndo: Sendable, Equatable {
    /// The event to show after the edit: the new event, the changed one, or the new series if the old one was split.
    /// nil after a deletion.
    public let event: EventID?
    package let calendar: CalendarID
    package let group: String
    let writes: Int
    let inverse: [CalendarWrite.Action]
    let notify: GuestNotification
}

/// What the user did.
public enum CalendarEditKind: String, Sendable {
    case create, update, delete, undo
}

/// A write to send.
package struct OutgoingCalendarWrite: Sendable {
    package var id: Int64
    package var calendar: RemoteCalendarID
    package var group: String
    package var kind: CalendarEditKind
    /// Server failures before this attempt.
    package var attempts: Int
    /// Names an exception by its own id if the server has given it one.
    package var write: CalendarWrite
}

// MARK: - Editing

extension Store {
    package func createEvent(_ draft: EventDraft, in calendar: CalendarID, notify: GuestNotification, account: AccountID) async throws -> CalendarUndo {
        try await write { db in
            let owner = try Self.requireEditable(calendar, account: account, db)
            let event = try draft.event(organizer: EmailAddress(email: owner.email))
            return try Self.enqueue([.insert(event, addsConference: draft.addsConference)], kind: .create, notify: notify, in: calendar, owner, db)
        }
    }

    package func updateEvent(_ occurrence: EventOccurrence, _ patch: EventPatch, scope: RecurrenceScope, notify: GuestNotification,
                             account: AccountID) async throws -> CalendarUndo {
        try await write { db in
            let place = try Self.locate(occurrence, account: account, db)
            let actions = try place.series.update(patch, at: place.key, scope: scope)
            return try Self.enqueue(actions, kind: .update, notify: notify, in: place.calendar, place.owner, db)
        }
    }

    package func deleteEvent(_ occurrence: EventOccurrence, scope: RecurrenceScope, notify: GuestNotification,
                             account: AccountID) async throws -> CalendarUndo {
        try await write { db in
            let place = try Self.locate(occurrence, account: account, db)
            let actions = try place.series.delete(at: place.key, scope: scope)
            return try Self.enqueue(actions, kind: .delete, notify: notify, in: place.calendar, place.owner, db)
        }
    }

    package func undoCalendarEdit(_ undo: CalendarUndo, account: AccountID) async throws {
        try await write { db in
            let owner = try Self.requireEditable(undo.calendar, account: account, db)
            let rows = try Row.fetchAll(db, sql: "SELECT id, root_remote_id, may_have_run FROM calendar_write WHERE group_id = ? ORDER BY id",
                                        arguments: [undo.group])
            let roots = Set(rows.map { RemoteEventID($0["root_remote_id"] as String) })
            var isUnsent = rows.count == undo.writes && rows.allSatisfy { !($0["may_have_run"] as Bool) }
            if isUnsent, let first = rows.first?["id"] as Int64? {
                for root in roots where isUnsent {
                    isUnsent = try !(Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM calendar_write WHERE calendar_id = ? AND root_remote_id = ? AND id > ? AND group_id != ?)
                        """, arguments: [undo.calendar, root.rawValue, first, undo.group]) ?? false)
                }
            }
            if isUnsent {
                // The server knows nothing about the edit: forget it.
                try db.execute(sql: "DELETE FROM calendar_write WHERE group_id = ?", arguments: [undo.group])
                for root in roots { try Self.recompute(root, in: undo.calendar, db) }
            } else {
                _ = try Self.enqueue(undo.inverse, kind: .undo, notify: undo.notify, in: undo.calendar, owner, db)
            }
        }
    }

    private struct Owner {
        var email: String
        var calendar: String

        func organized(_ event: RemoteEvent) -> Bool {
            guard let organizer = event.organizer?.email.lowercased() else { return true }
            // Events of a secondary calendar are organized by the calendar itself.
            return organizer == email.lowercased() || organizer == calendar.lowercased()
                || event.attendees.contains { $0.isSelf && $0.isOrganizer }
        }
    }

    private static func requireEditable(_ calendar: CalendarID, account: AccountID, _ db: Database) throws -> Owner {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.can_edit, c.remote_id, a.email FROM calendar c JOIN account a ON a.id = c.account_id WHERE c.id = ? AND c.account_id = ?
            """, arguments: [calendar, account]) else { throw CalendarEditError.eventNotFound }
        guard row["can_edit"] as Bool else { throw CalendarEditError.readOnlyCalendar }
        return Owner(email: row["email"], calendar: row["remote_id"])
    }

    /// The series of an occurrence and its place there. The occurrence may be older than the database: one that
    /// has become an exception since is found by its start.
    private static func locate(_ occurrence: EventOccurrence, account: AccountID, _ db: Database) throws
        -> (series: EventSeries, key: OccurrenceKey?, calendar: CalendarID, owner: Owner) {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM calendar_event WHERE id = ?", arguments: [occurrence.event]) else {
            throw CalendarEditError.eventNotFound
        }
        let calendar: CalendarID = row["calendar_id"]
        let owner = try requireEditable(calendar, account: account, db)
        let id: String = row["remote_id"]
        let series = try visibleSeries(.init((row["master_remote_id"] as String?) ?? id), in: calendar, db)
        guard let event = series.events.first(where: { $0.id.rawValue == id }) else { throw CalendarEditError.eventNotFound }
        let key = event.masterID != nil ? event.originalStart : event.recurrence.isEmpty ? nil : occurrence.time.key
        return (series, key, calendar, owner)
    }

    /// Queues the writes of one edit and shows their result.
    private static func enqueue(_ actions: [CalendarWrite.Action], kind: CalendarEditKind, notify: GuestNotification, in calendar: CalendarID,
                                _ owner: Owner, _ db: Database) throws -> CalendarUndo {
        let group = UUID().uuidString
        var series: [RemoteEventID: EventSeries] = [:]
        var inverse: [CalendarWrite.Action] = []
        for action in actions {
            let root = action.root
            var current = try series[root] ?? visibleSeries(root, in: calendar, db)
            // The inverse of the writes before this one is also what to do if this one is refused.
            try append(CalendarWrite(action: action, notify: notify), fallback: inverse, group: group, kind: kind, in: calendar, db)
            inverse = current.inverse(of: action, isOwn: owner.organized) + inverse
            current.apply(action)
            series[root] = current
        }
        for root in Set(actions.map(\.root)) { try recompute(root, in: calendar, db) }

        // The last write is the one that carries the user's change.
        let shown: RemoteEventID? = switch actions.last {
        case let .insert(event, _): event.id
        case let .patch(.event(id), _): id
        case let .patch(.occurrence(master, key), _): series[master]?.exception(at: key)?.id
        case .delete, nil: nil
        }
        let event = kind == .delete ? nil : try shown.flatMap {
            try EventID.fetchOne(db, sql: "SELECT id FROM calendar_event WHERE calendar_id = ? AND remote_id = ?", arguments: [calendar, $0.rawValue])
        }
        return CalendarUndo(event: event, calendar: calendar, group: group, writes: actions.count, inverse: inverse, notify: notify)
    }

    private static func append(_ write: CalendarWrite, fallback: [CalendarWrite.Action], group: String, kind: CalendarEditKind,
                               in calendar: CalendarID, _ db: Database) throws {
        let root = write.action.root
        if try serverState(root, in: calendar, db) == nil {
            // Without unconfirmed writes, what is visible is what the server has.
            try saveServerState(try visibleSeries(root, in: calendar, db), root: root, in: calendar, db)
        }
        try db.execute(sql: """
            INSERT INTO calendar_write (calendar_id, root_remote_id, group_id, kind, write_json, fallback_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, arguments: [calendar, root.rawValue, group, kind.rawValue, try DatabaseJSON.encode(write),
                             try DatabaseJSON.encode(fallback), Date().databaseMillis])
    }
}

// MARK: - Sending

extension Store {
    /// The next write to send, marked as possibly performed.
    package func takeCalendarWrite(account: AccountID) async throws -> OutgoingCalendarWrite? {
        try await write { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT w.*, c.remote_id AS calendar_remote_id FROM calendar_write w JOIN calendar c ON c.id = w.calendar_id
                WHERE c.account_id = ? ORDER BY w.id LIMIT 1
                """, arguments: [account]) else { return nil }
            var write = try DatabaseJSON.decode(CalendarWrite.self, from: row["write_json"])
            func resolved(_ target: CalendarWrite.Target) throws -> CalendarWrite.Target {
                guard case let .occurrence(master, key) = target,
                      let id = try Self.serverState(master, in: row["calendar_id"], db)?.exception(at: key)?.id,
                      !EventSeries.isProvisional(id) else { return target }
                return .event(id)
            }
            switch write.action {
            case .insert: break
            case let .patch(target, patch): write.action = .patch(try resolved(target), patch)
            case let .delete(target): write.action = .delete(try resolved(target))
            }
            try db.execute(sql: "UPDATE calendar_write SET may_have_run = 1 WHERE id = ?", arguments: [row["id"] as Int64])
            return OutgoingCalendarWrite(id: row["id"], calendar: .init(row["calendar_remote_id"] as String), group: row["group_id"],
                                         kind: CalendarEditKind(rawValue: row["kind"]) ?? .update, attempts: row["attempts"], write: write)
        }
    }

    /// The request definitely did not reach the server.
    package func calendarWriteWasNotSent(_ id: Int64) async throws {
        try await write { db in try db.execute(sql: "UPDATE calendar_write SET may_have_run = 0 WHERE id = ?", arguments: [id]) }
    }

    /// The server failed; the write stays in the queue.
    package func countCalendarWriteFailure(_ id: Int64) async throws {
        try await write { db in try db.execute(sql: "UPDATE calendar_write SET attempts = attempts + 1 WHERE id = ?", arguments: [id]) }
    }

    /// The server has performed the write.
    /// - Parameter event: the event as the server returned it.
    /// - Returns: the calendar has to be read anew, because the server decides what a change of a series does to its
    ///   exceptions. Its cursor is already dropped.
    package func confirmCalendarWrite(_ id: Int64, event: RemoteEvent?) async throws -> Bool {
        try await write { db in
            // The calendar may have been removed meanwhile, and its queue with it.
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM calendar_write WHERE id = ?", arguments: [id]) else { return false }
            let calendar: CalendarID = row["calendar_id"], root = RemoteEventID(row["root_remote_id"] as String)
            let action = try DatabaseJSON.decode(CalendarWrite.self, from: row["write_json"]).action
            var state = try Self.serverState(root, in: calendar, db) ?? EventSeries()
            var needsReload = false
            if case let .patch(.event, patch) = action { needsReload = patch.restores || state.events.contains { $0.masterID != nil } }
            state.apply(action)
            if let event { state.upsert(event) }
            try Self.saveServerState(state, root: root, in: calendar, db)
            try db.execute(sql: "DELETE FROM calendar_write WHERE id = ?", arguments: [id])
            try Self.recompute(root, in: calendar, db)
            if needsReload { try Self.dropCursor(calendar, db) }
            return needsReload
        }
    }

    /// The server refused the write for good: the edit is taken back, and what was already done for it is queued to be
    /// undone. The calendar's cursor is dropped, so that the next synchronization shows how things really are.
    /// - Returns: the title of the event, for the message.
    package func failCalendarWrite(_ id: Int64) async throws -> String? {
        try await write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM calendar_write WHERE id = ?", arguments: [id]) else { return nil }
            let calendar: CalendarID = row["calendar_id"], root: String = row["root_remote_id"], group: String = row["group_id"]
            let write = try DatabaseJSON.decode(CalendarWrite.self, from: row["write_json"])
            let title: String? = if case let .insert(event, _) = write.action { event.title }
                else { try Self.serverState(.init(root), in: calendar, db)?.main?.title }

            // Later writes to an event that was never created make no sense either.
            let isInsert = if case .insert = write.action { true } else { false }
            let dropped = try Row.fetchAll(db, sql: """
                SELECT id, root_remote_id FROM calendar_write
                WHERE id >= ? AND (group_id = ? OR (? AND calendar_id = ? AND root_remote_id = ?))
                """, arguments: [id, group, isInsert, calendar, root])
            for item in dropped { try db.execute(sql: "DELETE FROM calendar_write WHERE id = ?", arguments: [item["id"] as Int64]) }
            for root in Set(dropped.map { $0["root_remote_id"] as String }) { try Self.recompute(.init(root), in: calendar, db) }

            let fallback = try DatabaseJSON.decode([CalendarWrite.Action].self, from: row["fallback_json"])
            let undoGroup = UUID().uuidString
            for action in fallback {
                try Self.append(CalendarWrite(action: action, notify: write.notify), fallback: [], group: undoGroup, kind: .undo, in: calendar, db)
            }
            for root in Set(fallback.map(\.root)) { try Self.recompute(root, in: calendar, db) }
            try Self.dropCursor(calendar, db)
            return title
        }
    }

    package func hasCalendarWrites(account: AccountID) async throws -> Bool {
        try await read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM calendar_write w JOIN calendar c ON c.id = w.calendar_id WHERE c.account_id = ?)
                """, arguments: [account]) ?? false
        }
    }
}

// MARK: - State

extension Store {
    private static func dropCursor(_ calendar: CalendarID, _ db: Database) throws {
        try db.execute(sql: "UPDATE calendar SET cursor = NULL WHERE id = ?", arguments: [calendar])
    }

    /// nil: the series has no unconfirmed writes.
    private static func serverState(_ root: RemoteEventID, in calendar: CalendarID, _ db: Database) throws -> EventSeries? {
        try String.fetchOne(db, sql: "SELECT events_json FROM calendar_server_state WHERE calendar_id = ? AND root_remote_id = ?",
                            arguments: [calendar, root.rawValue])
            .map { EventSeries(try DatabaseJSON.decode([RemoteEvent].self, from: $0)) }
    }

    static func serverStates(in calendar: CalendarID, _ db: Database) throws -> [RemoteEventID: EventSeries] {
        let rows = try Row.fetchAll(db, sql: "SELECT root_remote_id, events_json FROM calendar_server_state WHERE calendar_id = ?", arguments: [calendar])
        return Dictionary(uniqueKeysWithValues: try rows.map {
            (RemoteEventID($0["root_remote_id"] as String), EventSeries(try DatabaseJSON.decode([RemoteEvent].self, from: $0["events_json"])))
        })
    }

    static func saveServerState(_ series: EventSeries, root: RemoteEventID, in calendar: CalendarID, _ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO calendar_server_state (calendar_id, root_remote_id, events_json) VALUES (?, ?, ?)
            ON CONFLICT (calendar_id, root_remote_id) DO UPDATE SET events_json = excluded.events_json
            """, arguments: [calendar, root.rawValue, try DatabaseJSON.encode(series.events)])
    }

    /// Shows the server's state with the unconfirmed writes on top. After the last of them the state is dropped.
    static func recompute(_ root: RemoteEventID, in calendar: CalendarID, _ db: Database) throws {
        guard var series = try serverState(root, in: calendar, db) else { return }
        let writes = try String.fetchAll(db, sql: "SELECT write_json FROM calendar_write WHERE calendar_id = ? AND root_remote_id = ? ORDER BY id",
                                         arguments: [calendar, root.rawValue])
        for write in writes { series.apply(try DatabaseJSON.decode(CalendarWrite.self, from: write).action) }
        let shown = try visibleSeries(root, in: calendar, db)
        for event in series.events where !shown.events.contains(event) { try save(event, in: calendar, db) }
        let kept = Set(series.events.map(\.id.rawValue))
        for id in try String.fetchAll(db, sql: "SELECT remote_id FROM calendar_event WHERE calendar_id = ? AND (remote_id = ? OR master_remote_id = ?)",
                                      arguments: [calendar, root.rawValue, root.rawValue]) where !kept.contains(id) {
            try db.execute(sql: "DELETE FROM calendar_event WHERE calendar_id = ? AND remote_id = ?", arguments: [calendar, id])
        }
        if writes.isEmpty {
            try db.execute(sql: "DELETE FROM calendar_server_state WHERE calendar_id = ? AND root_remote_id = ?", arguments: [calendar, root.rawValue])
        }
    }

    private static func visibleSeries(_ root: RemoteEventID, in calendar: CalendarID, _ db: Database) throws -> EventSeries {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM calendar_event WHERE calendar_id = ? AND (remote_id = ? OR master_remote_id = ?) ORDER BY id",
                                    arguments: [calendar, root.rawValue, root.rawValue])
        // An exception can be all-day in a series with hours, and the other way round: the series decides how its
        // occurrences are named.
        let master = rows.first { ($0["master_remote_id"] as String?) == nil }
        return EventSeries(try rows.map { try remoteEvent($0, inAllDaySeries: (master ?? $0)["is_all_day"]) })
    }

    private static func remoteEvent(_ row: Row, inAllDaySeries: Bool) throws -> RemoteEvent {
        let time = Self.time(row)
        return RemoteEvent(
            id: .init(row["remote_id"] as String), title: row["title"], location: row["location"], notes: row["notes"], time: time,
            recurrence: try (row["recurrence_json"] as String?).map { try DatabaseJSON.decode([String].self, from: $0) } ?? [],
            masterID: (row["master_remote_id"] as String?).map { .init($0) },
            originalStart: (row["original_start"] as Int64?).map {
                let date = Date(databaseMillis: $0)
                return inAllDaySeries ? .day(CalendarDay(date, in: .gmt)) : .instant(date)
            },
            status: EventStatus(rawValue: row["status"]) ?? .confirmed,
            organizer: try (row["organizer_json"] as String?).map { try DatabaseJSON.decode(EmailAddress.self, from: $0) },
            attendees: try DatabaseJSON.decode([EventAttendee].self, from: row["attendees_json"]),
            conferenceURL: row["conference_url"], webURL: row["web_url"], isTransparent: row["is_transparent"],
            updatedAt: (row["updated_at"] as Int64?).map(Date.init(databaseMillis:)))
    }
}
