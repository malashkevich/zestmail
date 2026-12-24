import Foundation
import GRDB
import ZestCore

// The queue of calendar writes. What is on the grid always equals "the server's state + unconfirmed writes": a
// synchronization cannot undo a write that has not been sent, and a refused write disappears without asking the
// server. The states are kept per series, because a write to a master changes its exceptions too.
//
// Each edit keeps its own rows until it is confirmed, so it can be undone separately. Rows are joined into one request
// only when it is time to send.

/// What undoes one edit. Opaque: pass it to `CalendarEngine.undo`. Lives as long as the app runs.
public struct CalendarUndo: Sendable, Equatable, Identifiable {
    /// `CalendarWriteFailure.edits` names a refused edit by it.
    public let id: UUID
    /// The event to show after the edit: the new event, the changed one, or the new series if the old one was split.
    /// nil after a deletion.
    public let event: EventID?
    let writes: Int
    let inverse: [CalendarStep]
    let notify: GuestNotification
}

/// What the user did.
public enum CalendarEditKind: String, Sendable {
    case create, update, delete, undo, move
    /// Answered an invitation.
    case respond
}

/// A write and the calendar it goes to: moving an event takes two calendars.
struct CalendarStep: Equatable, Sendable, Codable {
    var calendar: CalendarID
    var action: CalendarWrite.Action
    var place: SeriesPlace { SeriesPlace(calendar: calendar, root: action.root) }
}

/// Whose calendar it is.
struct CalendarOwner {
    var account: AccountID
    var email: String
    /// The calendar's remote id.
    var calendar: String

    func organized(_ event: RemoteEvent) -> Bool { organized(event.organizer, event.attendees) }

    func organized(_ organizer: EmailAddress?, _ attendees: [EventAttendee]) -> Bool {
        guard let organizer = organizer?.email.lowercased() else { return true }
        // Events of a secondary calendar are organized by the calendar itself.
        return organizer == email.lowercased() || organizer == calendar.lowercased()
            || attendees.contains { $0.isSelf && $0.isOrganizer }
    }
}

/// Where a single event or a series is.
struct SeriesPlace: Hashable, Sendable {
    var calendar: CalendarID
    var root: RemoteEventID
}

struct CalendarEditMemory: Sendable {
    /// Edits that cannot be undone: already undone, or refused by the server.
    var spent: Set<UUID> = []
    /// Events that got another id after an edit was made.
    var renamed: [SeriesPlace: RemoteEventID] = [:]

    func current(_ step: CalendarStep) -> CalendarStep {
        var step = step
        while let id = renamed[step.place] { step.action = step.action.renamed(to: id) }
        return step
    }
}

/// A request to send. It can do the work of several writes in a row to the same event.
package struct OutgoingCalendarWrite: Sendable {
    package var ids: [Int64]
    /// Those of `ids` that no earlier request contained.
    var fresh: [Int64]
    package var calendar: RemoteCalendarID
    package var kind: CalendarEditKind
    /// Server failures before this attempt.
    package var attempts: Int
    /// Names an exception by its own id if the server has given it one. nil: the writes cancel each other out (an event
    /// created and deleted), so there is nothing to send, only to confirm.
    package var write: CalendarWrite?
}

/// Edits the server has refused.
package struct RefusedCalendarEdits: Sendable {
    /// The title of the event, for the message.
    package var title: String?
    package var edits: Set<UUID>
}

/// One row of the queue.
private struct QueuedWrite {
    var id: Int64
    var step: CalendarStep
    var notify: GuestNotification
    var requestID: String
    var group: String
    var kind: CalendarEditKind
    var fallback: [CalendarStep]
    var mayHaveRun: Bool
    var isSeparate: Bool
    var attempts: Int

    init(_ row: Row) throws {
        let write = try DatabaseJSON.decode(CalendarWrite.self, from: row["write_json"])
        let calendar: CalendarID = row["calendar_id"]
        id = row["id"]; step = CalendarStep(calendar: calendar, action: write.action); notify = write.notify; requestID = write.requestID
        group = row["group_id"]; kind = CalendarEditKind(rawValue: row["kind"]) ?? .update
        // The first version of the queue kept actions of the row's own calendar.
        fallback = try (try? DatabaseJSON.decode([CalendarStep].self, from: row["fallback_json"]))
            ?? DatabaseJSON.decode([CalendarWrite.Action].self, from: row["fallback_json"]).map { CalendarStep(calendar: calendar, action: $0) }
        mayHaveRun = row["may_have_run"]; isSeparate = row["is_separate"]; attempts = row["attempts"]
    }

    static func all(_ db: Database, _ condition: String = "1", _ arguments: StatementArguments = []) throws -> [QueuedWrite] {
        try Row.fetchAll(db, sql: "SELECT * FROM calendar_write WHERE \(condition) ORDER BY id", arguments: arguments).map(QueuedWrite.init)
    }
}

// MARK: - Editing

extension Store {
    package func createEvent(_ draft: EventDraft, in calendar: CalendarID, notify: GuestNotification, account: AccountID) async throws -> CalendarUndo {
        try await write { db in
            let owner = try Self.requireEditable(calendar, account: account, db)
            let event = try draft.event(organizer: EmailAddress(email: owner.email))
            return try Self.enqueue([CalendarStep(calendar: calendar, action: .insert(event, addsConference: draft.addsConference))],
                                    kind: .create, notify: notify, db)
        }
    }

    package func updateEvent(_ occurrence: EventOccurrence, _ patch: EventPatch, scope: RecurrenceScope, notify: GuestNotification,
                             account: AccountID) async throws -> CalendarUndo {
        try await write { db in
            let place = try Self.locate(occurrence, account: account, db)
            let actions = try place.series.update(patch, at: place.key, scope: scope)
            return try Self.enqueue(actions.map { CalendarStep(calendar: place.calendar, action: $0) }, kind: .update, notify: notify, db)
        }
    }

    package func deleteEvent(_ occurrence: EventOccurrence, scope: RecurrenceScope, notify: GuestNotification,
                             account: AccountID) async throws -> CalendarUndo {
        try await write { db in
            let place = try Self.locate(occurrence, account: account, db)
            let actions = try place.series.delete(at: place.key, scope: scope)
            return try Self.enqueue(actions.map { CalendarStep(calendar: place.calendar, action: $0) }, kind: .delete, notify: notify, db)
        }
    }

    /// Moves the event, or the whole series, to another calendar of this or another account.
    package func moveEvent(_ occurrence: EventOccurrence, to target: CalendarID, notify: GuestNotification, account: AccountID) async throws -> CalendarUndo {
        try await write { db in
            let place = try Self.locate(occurrence, account: account, db)
            let destination = try Self.requireEditable(target, account: nil, db)
            guard target != place.calendar else {
                return CalendarUndo(id: UUID(), event: occurrence.event, writes: 0, inverse: [], notify: notify)
            }
            guard let event = place.series.main, place.owner.organized(event) else { throw CalendarEditError.notOrganizer }
            guard destination.account == account else {
                // Two services: create there, and only when that has worked delete here.
                let copies = try place.series.copy(to: EmailAddress(email: destination.email)).map { CalendarStep(calendar: target, action: $0) }
                return try Self.enqueue(copies + [CalendarStep(calendar: place.calendar, action: .delete(.event(event.id)))],
                                        kind: .move, notify: notify, db)
            }
            func move(from: CalendarID, to: CalendarID, _ remote: String) -> [CalendarStep] {
                [CalendarStep(calendar: from, action: .move(event.id, to: .init(remote))),
                 CalendarStep(calendar: to, action: .receive(event.id, place.series.events))]
            }
            return try Self.enqueue(move(from: place.calendar, to: target, destination.calendar), inverse: move(from: target, to: place.calendar, place.owner.calendar),
                                    kind: .move, notify: notify, db)
        }
    }

    /// Does nothing if the edit is already undone or the server refused it.
    package func undoCalendarEdit(_ undo: CalendarUndo) async throws {
        guard calendarEdits.withLock({ $0.spent.insert(undo.id).inserted }), undo.writes > 0 else { return }
        do {
            try await write { [self] db in
                var inverse = calendarEdits.withLock { memory in undo.inverse.map(memory.current) }
                for calendar in Set(inverse.map(\.calendar)) { _ = try Self.requireEditable(calendar, account: nil, db) }
                let rows = try QueuedWrite.all(db, "group_id = ?", [undo.id.uuidString])
                let places = Set(rows.map(\.step.place))
                if rows.count == undo.writes, !rows.contains(where: \.mayHaveRun),
                   try !QueuedWrite.all(db, "id > ? AND group_id != ?", [rows[0].id, undo.id.uuidString]).contains(where: { places.contains($0.step.place) }) {
                    // The server knows nothing about the edit: forget it.
                    try db.execute(sql: "DELETE FROM calendar_write WHERE group_id = ?", arguments: [undo.id.uuidString])
                    for place in places { try Self.recompute(place, db) }
                    return
                }
                // The event goes back the way it is now, not the way it was when it left.
                for index in inverse.indices.dropFirst() {
                    if case let .receive(id, _) = inverse[index].action, case .move = inverse[index - 1].action {
                        let now = try Self.visibleSeries(SeriesPlace(calendar: inverse[index - 1].calendar, root: id), db)
                        inverse[index].action = .receive(id, now.events)
                    }
                }
                _ = try Self.enqueue(inverse, inverse: [], kind: .undo, notify: undo.notify, db)
            }
        } catch {
            calendarEdits.withLock { _ = $0.spent.remove(undo.id) }
            throw error
        }
    }

    /// Answers an invitation.
    package func answerEvent(_ occurrence: EventOccurrence, _ response: AttendeeResponse, comment: String?, wholeSeries: Bool, notify: GuestNotification,
                             account: AccountID, now: Date) async throws -> CalendarUndo {
        try await write { db in
            let place = try Self.locate(occurrence, account: account, db)
            let actions = try place.series.answer(response, comment: comment, at: place.key, wholeSeries: wholeSeries, now: now)
                // The same answer again would only bother the organizer.
                .filter { !place.series.isAnswered($0) }
            guard !actions.isEmpty else { return CalendarUndo(id: UUID(), event: occurrence.event, writes: 0, inverse: [], notify: notify) }
            return try Self.enqueue(actions.map { CalendarStep(calendar: place.calendar, action: $0) }, kind: .respond, notify: notify, db)
        }
    }

    /// - Parameter account: the account the calendar has to belong to; nil for any.
    private static func requireEditable(_ calendar: CalendarID, account: AccountID?, _ db: Database) throws -> CalendarOwner {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.can_edit, c.remote_id, c.account_id, a.email FROM calendar c JOIN account a ON a.id = c.account_id WHERE c.id = ?
            """, arguments: [calendar]), account == nil || row["account_id"] == account else { throw CalendarEditError.eventNotFound }
        guard row["can_edit"] as Bool else { throw CalendarEditError.readOnlyCalendar }
        return CalendarOwner(account: row["account_id"], email: row["email"], calendar: row["remote_id"])
    }

    /// The series of an occurrence and its place there. The occurrence may be older than the database: one that
    /// has become an exception since is found by its start.
    private static func locate(_ occurrence: EventOccurrence, account: AccountID, _ db: Database) throws
        -> (series: EventSeries, key: OccurrenceKey?, calendar: CalendarID, owner: CalendarOwner) {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM calendar_event WHERE id = ?", arguments: [occurrence.event]) else {
            throw CalendarEditError.eventNotFound
        }
        let calendar: CalendarID = row["calendar_id"]
        let owner = try requireEditable(calendar, account: account, db)
        let id: String = row["remote_id"]
        let series = try visibleSeries(SeriesPlace(calendar: calendar, root: .init((row["master_remote_id"] as String?) ?? id)), db)
        guard let event = series.events.first(where: { $0.id.rawValue == id }) else { throw CalendarEditError.eventNotFound }
        let key = event.masterID != nil ? event.originalStart : event.recurrence.isEmpty ? nil : occurrence.time.key
        return (series, key, calendar, owner)
    }

    /// Queues the writes of one edit and shows their result.
    /// - Parameter given: what undoes the edit, if it cannot be worked out write by write.
    private static func enqueue(_ steps: [CalendarStep], inverse given: [CalendarStep]? = nil, kind: CalendarEditKind, notify: GuestNotification,
                                _ db: Database) throws -> CalendarUndo {
        let group = UUID()
        var series: [SeriesPlace: EventSeries] = [:]
        var inverse: [CalendarStep] = []
        for step in steps {
            var current = try series[step.place] ?? visibleSeries(step.place, db)
            // The inverse of the writes before this one is also what to do if this one is refused.
            try append(step, notify: notify, fallback: inverse, group: group, kind: kind, db)
            let owner = try requireEditable(step.calendar, account: nil, db)
            inverse = current.inverse(of: step.action, isOwn: owner.organized).map { CalendarStep(calendar: step.calendar, action: $0) } + inverse
            current.apply(step.action)
            series[step.place] = current
        }
        for place in Set(steps.map(\.place)) { try recompute(place, db) }

        // What a split or a move creates; otherwise the last write is the one that carries the user's change.
        let shown = steps.last { $0.action.isCreating }.map { ($0.calendar, $0.action.root) } ?? steps.last.flatMap { step in
            switch step.action {
            case let .patch(.occurrence(_, key), _): series[step.place]?.exception(at: key).map { (step.calendar, $0.id) }
            case let .patch(.event(id), _): (step.calendar, id)
            default: nil
            }
        }.map { $0 }
        let event = kind == .delete ? nil : try shown.flatMap {
            try EventID.fetchOne(db, sql: "SELECT id FROM calendar_event WHERE calendar_id = ? AND remote_id = ?", arguments: [$0.0, $0.1.rawValue])
        }
        return CalendarUndo(id: group, event: event, writes: steps.count, inverse: given ?? inverse, notify: notify)
    }

    private static func append(_ step: CalendarStep, notify: GuestNotification, fallback: [CalendarStep], group: UUID, kind: CalendarEditKind,
                               _ db: Database) throws {
        if try serverState(step.place, db) == nil {
            // Without unconfirmed writes, what is visible is what the server has.
            try saveServerState(try visibleSeries(step.place, db), at: step.place, db)
        }
        try db.execute(sql: """
            INSERT INTO calendar_write (calendar_id, root_remote_id, group_id, kind, write_json, fallback_json, created_at, waits_for)
            VALUES (?, ?, ?, ?, ?, ?, ?, (SELECT COUNT(*) FROM calendar_write WHERE group_id = ?))
            """, arguments: [step.calendar, step.action.root.rawValue, group.uuidString, kind.rawValue,
                             try DatabaseJSON.encode(CalendarWrite(action: step.action, notify: notify)),
                             try DatabaseJSON.encode(fallback), Date().databaseMillis, group.uuidString])
    }
}

// MARK: - Sending

extension Store {
    /// A write is sent after the earlier ones to the same event and the earlier ones of the same edit, which may be in
    /// another account.
    private static let readySQL = """
        FROM calendar_write w JOIN calendar c ON c.id = w.calendar_id
        WHERE c.account_id = ? AND NOT EXISTS (
            SELECT 1 FROM calendar_write q WHERE q.id < w.id
            AND (q.group_id = w.group_id OR (q.calendar_id = w.calendar_id AND q.root_remote_id = w.root_remote_id)))
        """

    /// The writes that can be sent now. Observed: another account may have cleared the way for one.
    package func readyCalendarWrites(of account: AccountID) -> StoreQuery<[Int64]> {
        StoreQuery(reader: writer, regions: nil) { db in
            try Int64.fetchAll(db, sql: "SELECT w.id \(Self.readySQL) ORDER BY w.id", arguments: [account])
        }
    }

    /// The next request to send. Its writes are marked as possibly performed.
    package func takeCalendarWrite(account: AccountID) async throws -> OutgoingCalendarWrite? {
        try await write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT w.*, c.remote_id AS calendar_remote_id \(Self.readySQL) ORDER BY w.id LIMIT 1",
                                             arguments: [account]) else { return nil }
            let first = try QueuedWrite(row)
            let place = first.step.place
            let (writes, joined) = try Self.join(first, db)
            var write = joined
            func resolved(_ target: CalendarWrite.Target) throws -> CalendarWrite.Target {
                guard case let .occurrence(_, key) = target, let id = try Self.serverState(place, db)?.exception(at: key)?.id,
                      !EventSeries.isProvisional(id) else { return target }
                return .event(id)
            }
            switch write?.action {
            case let .patch(target, patch): write?.action = .patch(try resolved(target), patch)
            case let .delete(target): write?.action = .delete(try resolved(target))
            case .insert, .restore, .move, .receive, nil: break
            }
            let ids = writes.map(\.id)
            for id in ids { try db.execute(sql: "UPDATE calendar_write SET may_have_run = 1 WHERE id = ?", arguments: [id]) }
            return OutgoingCalendarWrite(ids: ids, fresh: writes.filter { !$0.mayHaveRun }.map(\.id),
                                         calendar: .init(row["calendar_remote_id"] as String), kind: first.kind, attempts: first.attempts, write: write)
        }
    }

    /// Joins the writes that follow `first` to the same event, as long as one request can do the work of all.
    private static func join(_ first: QueuedWrite, _ db: Database) throws -> ([QueuedWrite], CalendarWrite?) {
        var writes = [first]
        var write = CalendarWrite(action: first.step.action, notify: first.notify, requestID: first.requestID)
        guard !first.isSeparate else { return (writes, write) }
        let place = first.step.place
        let queue = try QueuedWrite.all(db, "id > ?", [first.id])
        // Up to the first write that has to wait for another event.
        var next: [QueuedWrite] = []
        for item in queue where item.step.place == place {
            let earlier = try Int64.fetchAll(db, sql: "SELECT id FROM calendar_write WHERE group_id = ? AND id < ?", arguments: [item.group, item.id])
            guard Set(earlier).isSubset(of: (writes + next).map(\.id)), !item.isSeparate else { break }
            next.append(item)
        }

        func isDeletion(_ item: QueuedWrite) -> Bool { item.step.action == .delete(.event(place.root)) }
        func changesOnly(_ items: some Sequence<QueuedWrite>) -> Bool {
            items.allSatisfy { switch $0.step.action { case .patch, .delete: true; default: false } }
        }
        // An answer is for the organizer, who has to get it even if the event is deleted right after.
        func answers(_ item: QueuedWrite) -> Bool { if case let .patch(_, patch) = item.step.action { patch.answer != nil } else { false } }
        if let end = next.firstIndex(where: isDeletion), changesOnly(next[...end]), first.step.action.isCreating || !(writes + next[...end]).contains(where: answers) {
            let all = writes + next[...end]
            if case .insert = first.step.action, !all.contains(where: \.mayHaveRun) { return (all, nil) }
            // What is about to be deleted does not have to be changed first.
            if changesOnly([first]), !isDeletion(first) {
                return (all, CalendarWrite(action: next[end].step.action, notify: next[end].notify, requestID: next[end].requestID))
            }
        }
        // If the server has already got an insert, it would not look at the changes in a repeated one.
        if case .insert = first.step.action, first.mayHaveRun { return (writes, write) }
        for item in next {
            guard item.notify == first.notify, let action = write.action.merged(with: item.step.action) else { break }
            if case let .patch(_, patch) = item.step.action, patch.conference == .add { write.requestID = item.requestID }
            write.action = action
            writes.append(item)
        }
        return (writes, write)
    }

    /// The request definitely did not reach the server.
    package func calendarWriteWasNotSent(_ outgoing: OutgoingCalendarWrite) async throws {
        try await write { db in
            // An earlier attempt may still have got through.
            for id in outgoing.fresh { try db.execute(sql: "UPDATE calendar_write SET may_have_run = 0 WHERE id = ?", arguments: [id]) }
        }
    }

    /// The server failed; the writes stay in the queue.
    package func countCalendarWriteFailure(_ outgoing: OutgoingCalendarWrite) async throws {
        try await write { db in
            for id in outgoing.ids { try db.execute(sql: "UPDATE calendar_write SET attempts = attempts + 1 WHERE id = ?", arguments: [id]) }
        }
    }

    /// The server refused several writes sent as one. Only one of them may be to blame, so they are sent one by one.
    package func separateCalendarWrites(_ outgoing: OutgoingCalendarWrite) async throws {
        try await write { db in
            for id in outgoing.ids {
                try db.execute(sql: "UPDATE calendar_write SET is_separate = 1, may_have_run = 0 WHERE id = ?", arguments: [id])
            }
        }
    }

    /// The server cannot bring back a deleted event: creates a copy of it instead, under another id.
    /// - Returns: false if the event must not be copied.
    package func copyInsteadOfRestoring(_ outgoing: OutgoingCalendarWrite) async throws -> Bool {
        try await write { [self] db in
            guard let id = outgoing.ids.first, let item = try QueuedWrite.all(db, "id = ?", [id]).first,
                  case let .restore(event, true) = item.step.action, event.providerData != nil else { return false }
            let copy = event.copy()
            try rename(item.step.place, to: copy.id, db)
            let write = CalendarWrite(action: .insert(copy, addsConference: event.conferenceURL != nil), notify: item.notify, requestID: item.requestID)
            try db.execute(sql: "UPDATE calendar_write SET write_json = ?, may_have_run = 0, attempts = 0 WHERE id = ?",
                           arguments: [try DatabaseJSON.encode(write), id])
            try Self.recompute(SeriesPlace(calendar: item.step.calendar, root: copy.id), db)
            return true
        }
    }

    /// The server has performed the writes.
    /// - Parameter event: the event as the server returned it.
    /// - Returns: a calendar has to be read anew, because the server decides what a change of a series does to its
    ///   exceptions. Its cursor is already dropped.
    package func confirmCalendarWrite(_ outgoing: OutgoingCalendarWrite, event: RemoteEvent?) async throws -> Bool {
        try await write { [self] db in
            var needsReload = false
            for id in outgoing.ids {
                // The calendar may have been removed meanwhile, and its queue with it.
                guard let item = try QueuedWrite.all(db, "id = ?", [id]).first else { continue }
                let place = item.step.place
                var state = try Self.serverState(place, db) ?? EventSeries()
                switch item.step.action {
                case let .patch(.event, patch):
                    if patch.restores || state.events.contains(where: { $0.masterID != nil }) { needsReload = true }
                case .restore: needsReload = true
                case .insert, .patch, .delete, .move, .receive: break
                }
                state.apply(item.step.action)
                if id == outgoing.ids.last, let event, case .move = item.step.action {
                    try received(event, item, db)
                    needsReload = true
                } else if id == outgoing.ids.last, let event {
                    state.upsert(event)
                }
                try Self.saveServerState(state, at: place, db)
                try Self.finish(item, db)
                try Self.recompute(place, db)
                if needsReload { try Self.dropCursor(place.calendar, db) }
            }
            return needsReload
        }
    }

    private static func finish(_ item: QueuedWrite, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM calendar_write WHERE id = ?", arguments: [item.id])
        try db.execute(sql: "UPDATE calendar_write SET waits_for = MAX(0, waits_for - 1) WHERE group_id = ? AND id > ?", arguments: [item.group, item.id])
    }

    /// The event has arrived in its new calendar.
    private func received(_ event: RemoteEvent, _ move: QueuedWrite, _ db: Database) throws {
        guard let item = try QueuedWrite.all(db, "group_id = ? AND id > ?", [move.group, move.id]).first(where: {
            if case .receive = $0.step.action { $0.step.action.root == move.step.action.root } else { false }
        }) else { return }
        var place = item.step.place
        var state = try Self.serverState(place, db) ?? EventSeries()
        state.apply(item.step.action)
        try Self.saveServerState(state, at: place, db)
        try Self.finish(item, db)
        if event.id != place.root {
            try rename(place, to: event.id, db)
            place.root = event.id
        }
        try Self.recompute(place, db)
        try Self.dropCursor(place.calendar, db)
    }

    /// The server refused the writes for good: their edits are taken back, along with the later ones that make no sense
    /// without them, and what was already done for them is queued to be undone. The cursors are dropped, so that the next
    /// synchronization shows how things really are.
    package func failCalendarWrite(_ outgoing: OutgoingCalendarWrite) async throws -> RefusedCalendarEdits {
        try await write { [self] db in try refuse(outgoing.ids, db) }
    }

    /// Takes back the edits that lost a part of theirs with a calendar. Called after calendars are deleted: otherwise a
    /// move to a removed account would go on with deleting the original.
    func refuseOrphanedWrites(_ db: Database) throws {
        let orphans = try Int64.fetchAll(db, sql: """
            SELECT id FROM calendar_write w
            WHERE waits_for > (SELECT COUNT(*) FROM calendar_write q WHERE q.group_id = w.group_id AND q.id < w.id)
            """)
        if !orphans.isEmpty { _ = try refuse(orphans, db) }
    }

    private func refuse(_ ids: [Int64], _ db: Database) throws -> RefusedCalendarEdits {
        let queue = try QueuedWrite.all(db)
        guard let first = queue.first(where: { ids.contains($0.id) }) else { return RefusedCalendarEdits(title: nil, edits: []) }
        let title: String? = switch first.step.action {
        case let .insert(event, _), let .restore(event, _): event.title
        default: try Self.serverState(first.step.place, db)?.main?.title
        }

        var dropped: Set<Int64> = Set(ids)
        var groups: Set<String> = []
        var handled: Set<Int64> = []
        /// Events that will not come to exist, and the write that was to create them.
        var missing: [SeriesPlace: Int64] = [:]
        var isComplete = false
        while !isComplete {
            isComplete = true
            for item in queue where !handled.contains(item.id) {
                guard dropped.contains(item.id) || groups.contains(item.group) || missing[item.step.place].map({ $0 < item.id }) == true else { continue }
                handled.insert(item.id)
                dropped.insert(item.id)
                groups.insert(item.group)
                if item.step.action.isCreating { missing[item.step.place] = item.id }
                isComplete = false
            }
        }
        for id in dropped { try db.execute(sql: "DELETE FROM calendar_write WHERE id = ?", arguments: [id]) }
        let gone = queue.filter { dropped.contains($0.id) }
        for place in Set(gone.map(\.step.place)) { try Self.recompute(place, db) }

        let undoing = UUID()
        var seen: Set<String> = []
        // The first write of an edit that is left knows how to undo those that are done.
        for item in gone where seen.insert(item.group).inserted {
            let steps = try item.fallback.filter {
                try missing[$0.place] == nil && Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM calendar WHERE id = ?)", arguments: [$0.calendar]) == true
            }
            for step in steps { try Self.append(step, notify: item.notify, fallback: [], group: undoing, kind: .undo, db) }
            for place in Set(steps.map(\.place)) { try Self.recompute(place, db) }
        }
        for calendar in Set(gone.map(\.step.calendar)) { try Self.dropCursor(calendar, db) }
        let edits = Set(groups.compactMap(UUID.init(uuidString:)))
        calendarEdits.withLock { $0.spent.formUnion(edits) }
        return RefusedCalendarEdits(title: title, edits: edits)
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

    /// The event got another id: everything that refers to it follows, and its row stays the same.
    private func rename(_ place: SeriesPlace, to id: RemoteEventID, _ db: Database) throws {
        guard place.root != id else { return }
        var destinations: [CalendarID] = []
        for item in try QueuedWrite.all(db) {
            let fallback = item.fallback.map { $0.place == place ? CalendarStep(calendar: $0.calendar, action: $0.action.renamed(to: id)) : $0 }
            var action = item.step.action
            if item.step.place == place {
                action = action.renamed(to: id)
                // The other end of a move names the event too.
                if case .move = action {
                    destinations += try QueuedWrite.all(db, "group_id = ? AND id > ?", [item.group, item.id]).map(\.step.calendar)
                }
            }
            guard action != item.step.action || fallback != item.fallback else { continue }
            try db.execute(sql: "UPDATE calendar_write SET root_remote_id = ?, write_json = ?, fallback_json = ? WHERE id = ?", arguments: [
                action.root.rawValue, try DatabaseJSON.encode(CalendarWrite(action: action, notify: item.notify, requestID: item.requestID)),
                try DatabaseJSON.encode(fallback), item.id,
            ])
        }
        if let state = try Self.serverState(place, db) {
            try db.execute(sql: "DELETE FROM calendar_server_state WHERE calendar_id = ? AND root_remote_id = ?",
                           arguments: [place.calendar, place.root.rawValue])
            try Self.saveServerState(EventSeries(state.events.map { $0.renamed(to: id) }), at: SeriesPlace(calendar: place.calendar, root: id), db)
        }
        try db.execute(sql: "UPDATE calendar_event SET remote_id = ? WHERE calendar_id = ? AND remote_id = ?",
                       arguments: [id.rawValue, place.calendar, place.root.rawValue])
        try db.execute(sql: "UPDATE calendar_event SET master_remote_id = ? WHERE calendar_id = ? AND master_remote_id = ?",
                       arguments: [id.rawValue, place.calendar, place.root.rawValue])
        calendarEdits.withLock { $0.renamed[place] = id }
        for calendar in Set(destinations) where calendar != place.calendar {
            try rename(SeriesPlace(calendar: calendar, root: place.root), to: id, db)
        }
    }

    /// nil: the series has no unconfirmed writes.
    private static func serverState(_ place: SeriesPlace, _ db: Database) throws -> EventSeries? {
        try String.fetchOne(db, sql: "SELECT events_json FROM calendar_server_state WHERE calendar_id = ? AND root_remote_id = ?",
                            arguments: [place.calendar, place.root.rawValue])
            .map { EventSeries(try DatabaseJSON.decode([RemoteEvent].self, from: $0)) }
    }

    static func serverStates(in calendar: CalendarID, _ db: Database) throws -> [RemoteEventID: EventSeries] {
        let rows = try Row.fetchAll(db, sql: "SELECT root_remote_id, events_json FROM calendar_server_state WHERE calendar_id = ?", arguments: [calendar])
        return Dictionary(uniqueKeysWithValues: try rows.map {
            (RemoteEventID($0["root_remote_id"] as String), EventSeries(try DatabaseJSON.decode([RemoteEvent].self, from: $0["events_json"])))
        })
    }

    static func saveServerState(_ series: EventSeries, at place: SeriesPlace, _ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO calendar_server_state (calendar_id, root_remote_id, events_json) VALUES (?, ?, ?)
            ON CONFLICT (calendar_id, root_remote_id) DO UPDATE SET events_json = excluded.events_json
            """, arguments: [place.calendar, place.root.rawValue, try DatabaseJSON.encode(series.events)])
    }

    /// Shows the server's state with the unconfirmed writes on top. After the last of them the state is dropped.
    static func recompute(_ place: SeriesPlace, _ db: Database) throws {
        guard var series = try serverState(place, db) else { return }
        let writes = try String.fetchAll(db, sql: "SELECT write_json FROM calendar_write WHERE calendar_id = ? AND root_remote_id = ? ORDER BY id",
                                         arguments: [place.calendar, place.root.rawValue])
        for write in writes { series.apply(try DatabaseJSON.decode(CalendarWrite.self, from: write).action) }
        let shown = try visibleSeries(place, db)
        for event in series.events where !shown.events.contains(event) { try save(event, in: place.calendar, db) }
        let kept = Set(series.events.map(\.id.rawValue))
        for id in try String.fetchAll(db, sql: "SELECT remote_id FROM calendar_event WHERE calendar_id = ? AND (remote_id = ? OR master_remote_id = ?)",
                                      arguments: [place.calendar, place.root.rawValue, place.root.rawValue]) where !kept.contains(id) {
            try db.execute(sql: "DELETE FROM calendar_event WHERE calendar_id = ? AND remote_id = ?", arguments: [place.calendar, id])
        }
        if writes.isEmpty {
            try db.execute(sql: "DELETE FROM calendar_server_state WHERE calendar_id = ? AND root_remote_id = ?", arguments: [place.calendar, place.root.rawValue])
        }
    }

    static func visibleSeries(_ place: SeriesPlace, _ db: Database) throws -> EventSeries {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM calendar_event WHERE calendar_id = ? AND (remote_id = ? OR master_remote_id = ?) ORDER BY id",
                                    arguments: [place.calendar, place.root.rawValue, place.root.rawValue])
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
            originalStart: (row["original_start"] as Int64?).map { Self.key($0, isAllDay: inAllDaySeries) },
            status: EventStatus(rawValue: row["status"]) ?? .confirmed,
            organizer: try (row["organizer_json"] as String?).map { try DatabaseJSON.decode(EmailAddress.self, from: $0) },
            attendees: try DatabaseJSON.decode([EventAttendee].self, from: row["attendees_json"]),
            conferenceURL: row["conference_url"], webURL: row["web_url"], isTransparent: row["is_transparent"],
            updatedAt: (row["updated_at"] as Int64?).map(Date.init(databaseMillis:)), providerData: row["provider_data"],
            iCalUID: row["ical_uid"], sequence: row["sequence"],
            reminders: try reminders(row))
    }
}
