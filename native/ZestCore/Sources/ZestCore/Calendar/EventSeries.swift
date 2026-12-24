import Foundation

/// A single event, or a series with its exceptions: everything one write can affect. Predicts what a write does, for
/// the local database and for the fake server.
package struct EventSeries: Sendable, Equatable {
    package var events: [RemoteEvent]
    package init(_ events: [RemoteEvent] = []) { self.events = events }

    /// Marks the id of an exception the server has not named yet. Servers do not use a colon in ids.
    private static let provisionalPrefix = "local:"
    package static func isProvisional(_ id: RemoteEventID) -> Bool { id.rawValue.hasPrefix(provisionalPrefix) }

    /// The event itself, or the master. nil for an invitation to one occurrence of someone's series.
    package var main: RemoteEvent? { events.first { $0.masterID == nil } }
    var exceptions: [RemoteEvent] { events.filter { $0.masterID != nil } }

    package func exception(at key: OccurrenceKey) -> RemoteEvent? { events.first { $0.masterID != nil && $0.originalStart == key } }

    /// The event at `key`, whether or not it is an exception. nil: the series has no such occurrence.
    package func occurrence(at key: OccurrenceKey) -> RemoteEvent? {
        if let exception = exception(at: key) { return exception }
        guard let master = main, RecurrenceEditing.contains(key, time: master.time, lines: master.recurrence) else { return nil }
        return plain(key, of: master)
    }

    /// An occurrence as the master has it.
    private func plain(_ key: OccurrenceKey, of master: RemoteEvent) -> RemoteEvent {
        var event = master
        event.id = RemoteEventID("\(Self.provisionalPrefix)\(master.id.rawValue)/\(key.basic)")
        event.time = master.time.moved(to: key)
        event.recurrence = []
        event.masterID = master.id
        event.originalStart = key
        return event
    }

    /// Puts in what the server says. The server's exception replaces the predicted one, though their ids differ.
    package mutating func upsert(_ event: RemoteEvent) {
        events.removeAll { $0.id == event.id || (event.masterID != nil && $0.masterID == event.masterID && $0.originalStart == event.originalStart) }
        events.append(event)
    }

    package mutating func remove(_ id: RemoteEventID) {
        // A deleted series takes its exceptions with it.
        events.removeAll { $0.id == id || $0.masterID == id }
    }

    // MARK: - Applying a write

    /// A write to something that is not there changes nothing.
    package mutating func apply(_ action: CalendarWrite.Action) {
        switch action {
        case let .insert(event, _):
            upsert(event)
        case let .restore(event, _):
            upsert(event)
        case let .move(id, _):
            remove(id)
        case let .receive(_, events):
            self.events = events
        case let .patch(target, patch):
            guard let old = find(target) else { return }
            var new = old
            if patch.restores, old.status == .cancelled, let master = main, let key = old.originalStart {
                // A cancelled exception has no content of its own.
                new = plain(key, of: master)
                new.id = old.id
            }
            new.apply(patch)
            upsert(new)
            if new.masterID == nil { updateExceptions(from: old, to: new, patch) }
        case let .delete(target):
            guard let event = find(target) else { return }
            guard let master = event.masterID, let key = event.originalStart else { return remove(event.id) }
            upsert(RemoteEvent(id: event.id, time: event.time, masterID: master, originalStart: key, status: .cancelled,
                               iCalUID: event.iCalUID, sequence: event.sequence))
        }
    }

    private func find(_ target: CalendarWrite.Target) -> RemoteEvent? {
        switch target {
        case let .event(id): events.first { $0.id == id }
        case let .occurrence(_, key): occurrence(at: key)
        }
    }

    private mutating func updateExceptions(from old: RemoteEvent, to new: RemoteEvent, _ patch: EventPatch) {
        events = events.compactMap { event in
            guard event.masterID != nil, let key = event.originalStart else { return event }
            guard RecurrenceEditing.contains(key, time: new.time, lines: new.recurrence) else { return nil }
            return event.status == .cancelled ? event : event.following(old, to: new)
        }
    }

    // MARK: - Undoing

    /// The writes that bring back this state after `action` has been performed on it. A move is undone by a move back,
    /// which takes more than this series.
    /// - Parameter isOwn: the event was organized here, so it may be created anew. Someone else's can only be
    ///   restored.
    package func inverse(of action: CalendarWrite.Action, isOwn: (RemoteEvent) -> Bool) -> [CalendarWrite.Action] {
        switch action {
        case let .insert(event, _):
            return [.delete(.event(event.id))]
        case let .restore(event, _):
            return [.delete(.event(event.id))]
        case .move, .receive:
            return []
        case let .patch(target, patch):
            guard let event = find(target) else { return [] }
            if event.status == .cancelled { return [.delete(target)] }
            var after = self
            after.apply(action)
            let lost = event.masterID == nil ? exceptions.filter { exception in
                exception.originalStart.map { after.exception(at: $0) == nil } ?? false
            } : []
            return [.patch(target, event.values(replacedBy: patch))] + Self.recreate(lost, of: event)
        case let .delete(target):
            guard let event = find(target), event.status != .cancelled else { return [] }
            if event.masterID != nil { return [.patch(target, event.everything(in: main))] }
            return [.restore(event, canCopy: isOwn(event))] + Self.recreate(exceptions, of: event)
        }
    }

    private static func recreate(_ exceptions: [RemoteEvent], of master: RemoteEvent) -> [CalendarWrite.Action] {
        exceptions.compactMap { event in
            guard let key = event.originalStart else { return nil }
            let target = CalendarWrite.Target.occurrence(of: master.id, at: key)
            return event.status == .cancelled ? .delete(target) : .patch(target, event.everything(in: master))
        }
    }
}

extension CalendarWrite.Action {
    /// The single event or the series the write belongs to. Not for a write that names an exception by its own id.
    package var root: RemoteEventID {
        switch self {
        case let .insert(event, _), let .restore(event, _): event.id
        case let .move(id, _), let .receive(id, _): id
        case let .patch(.event(id), _), let .delete(.event(id)): id
        case let .patch(.occurrence(master, _), _), let .delete(.occurrence(master, _)): master
        }
    }

    /// The event does not exist before this write.
    package var isCreating: Bool {
        switch self {
        case .insert, .restore, .receive: true
        case .patch, .delete, .move: false
        }
    }

    /// One write that does the work of this one and then `next`; nil if it takes two.
    package func merged(with next: CalendarWrite.Action) -> CalendarWrite.Action? {
        switch (self, next) {
        case let (.insert(event, addsConference), .patch(.event(id), patch)) where id == event.id:
            var event = event
            event.apply(patch)
            return .insert(event, addsConference: patch.conference.map { $0 == .add } ?? addsConference)
        case let (.patch(target, first), .patch(other, second)) where target == other && (first.answer == nil) == (second.answer == nil):
            var patch = EventPatch(
                title: second.title ?? first.title, location: second.location ?? first.location, notes: second.notes ?? first.notes,
                time: second.time ?? first.time, recurrence: second.recurrence ?? first.recurrence,
                attendees: second.attendees ?? first.attendees, conference: second.conference ?? first.conference,
                isTransparent: second.isTransparent ?? first.isTransparent, reminders: second.reminders ?? first.reminders)
            patch.restores = first.restores || second.restores
            patch.providerData = second.providerData ?? first.providerData
            patch.answer = second.answer ?? first.answer
            return .patch(target, patch)
        default:
            return nil
        }
    }

    /// The same write for an event that got another id. The write has to belong to it.
    package func renamed(to id: RemoteEventID) -> CalendarWrite.Action {
        func rename(_ target: CalendarWrite.Target) -> CalendarWrite.Target {
            if case let .occurrence(_, key) = target { .occurrence(of: id, at: key) } else { .event(id) }
        }
        switch self {
        case let .insert(event, addsConference): return .insert(event.renamed(to: id), addsConference: addsConference)
        case let .restore(event, canCopy): return .restore(event.renamed(to: id), canCopy: canCopy)
        case let .patch(target, patch): return .patch(rename(target), patch)
        case let .delete(target): return .delete(rename(target))
        case let .move(_, calendar): return .move(id, to: calendar)
        case let .receive(_, events): return .receive(id, events.map { $0.renamed(to: id) })
        }
    }
}

extension RemoteEventID {
    /// An id for a new event: digits and the letters a to f, which every provider accepts.
    package static func new() -> RemoteEventID {
        RemoteEventID(UUID().uuidString.lowercased().filter { $0 != "-" })
    }
}

extension RemoteEvent {
    mutating func apply(_ patch: EventPatch) {
        if let title = patch.title { self.title = title }
        if let location = patch.location { self.location = location.isEmpty ? nil : location }
        if let notes = patch.notes { self.notes = notes.isEmpty ? nil : notes }
        if let time = patch.time { self.time = time }
        if let recurrence = patch.recurrence { self.recurrence = recurrence }
        if let attendees = patch.attendees { self.attendees = attendees }
        if patch.conference == .remove { conferenceURL = nil }
        if let isTransparent = patch.isTransparent { self.isTransparent = isTransparent }
        if let reminders = patch.reminders { self.reminders = reminders }
        if patch.restores { status = .confirmed }
        if let providerData = patch.providerData { self.providerData = providerData }
        if let answer = patch.answer, let index = attendees.firstIndex(where: \.isSelf) {
            attendees[index].response = answer.response
            if let comment = answer.comment { attendees[index].comment = comment.isEmpty ? nil : comment }
        }
    }

    /// The present values of the fields `patch` changes.
    fileprivate func values(replacedBy patch: EventPatch) -> EventPatch {
        var old = EventPatch(title: patch.title.map { _ in title }, location: patch.location.map { _ in location ?? "" },
                             notes: patch.notes.map { _ in notes ?? "" }, time: patch.time.map { _ in time },
                             recurrence: patch.recurrence.map { _ in recurrence }, attendees: patch.attendees.map { _ in attendees },
                             conference: patch.conference.flatMap {
                                 switch $0 {
                                 case .add: conferenceURL == nil ? .remove : nil
                                 case .remove: conferenceURL == nil ? nil : .add
                                 }
                             }, isTransparent: patch.isTransparent.map { _ in isTransparent },
                             reminders: patch.reminders.map { _ in reminders ?? .calendarDefault })
        if let answer = patch.answer, let me = attendees.first(where: \.isSelf) {
            old.answer = .init(email: me.email, response: me.response, comment: me.comment ?? answer.comment.map { _ in "" })
        }
        return old
    }

    /// What this exception did not have of its own follows the change of the series.
    fileprivate func following(_ old: RemoteEvent, to new: RemoteEvent) -> RemoteEvent {
        var event = self
        if title == old.title { event.title = new.title }
        if location == old.location { event.location = new.location }
        if notes == old.notes { event.notes = new.notes }
        if attendees == old.attendees { event.attendees = new.attendees }
        if conferenceURL == old.conferenceURL { event.conferenceURL = new.conferenceURL }
        if isTransparent == old.isTransparent { event.isTransparent = new.isTransparent }
        if reminders == old.reminders { event.reminders = new.reminders }
        return event
    }

    /// Everything a restored exception needs, in case the server does not remember it.
    fileprivate func everything(in master: RemoteEvent?) -> EventPatch {
        var patch = EventPatch(title: title, location: location ?? "", notes: notes ?? "", time: time,
                               recurrence: recurrence.isEmpty ? nil : recurrence, attendees: attendees, isTransparent: isTransparent)
        patch.restores = true
        // Only what is the exception's own: the visibility of one occurrence can spread over the whole series.
        if providerData != master?.providerData { patch.providerData = providerData }
        // The provider's data can hold older reminders, so they never go without these.
        if patch.providerData != nil || reminders != master?.reminders { patch.reminders = reminders }
        return patch
    }

    /// The event, or an exception of it, after the event got another id.
    package func renamed(to id: RemoteEventID) -> RemoteEvent {
        var event = self
        if masterID == nil { event.id = id } else { event.masterID = id }
        return event
    }

    /// The same event under a new id, without what only the server can give.
    package func copy() -> RemoteEvent {
        var event = self
        event.id = .new()
        event.conferenceURL = nil; event.webURL = nil; event.updatedAt = nil
        event.iCalUID = nil; event.sequence = nil
        return event
    }
}

// MARK: - From the user's intent to writes

extension EventSeries {
    /// - Parameter key: the occurrence the user is looking at; nil for a single event.
    package func update(_ patch: EventPatch, at key: OccurrenceKey?, scope: RecurrenceScope) throws -> [CalendarWrite.Action] {
        guard let key else {
            guard let event = main else { throw CalendarEditError.eventNotFound }
            return [.patch(.event(event.id), try patch.prepared(for: event))]
        }
        guard let current = occurrence(at: key), current.status != .cancelled, let masterID = current.masterID else {
            throw CalendarEditError.eventNotFound
        }
        var patch = try patch.prepared(for: current)
        // A series is moved only when the occurrence was: an exception keeps its own time otherwise.
        if patch.time == current.time, scope != .this { patch.time = nil }

        // An invitation to one occurrence has no series to change.
        guard scope != .this, let master = main else {
            patch.recurrence = nil
            return [.patch(.occurrence(of: masterID, at: key), patch)]
        }
        let isWhole = scope == .all || key == master.time.key
        let start = isWhole ? master.time : master.time.moved(to: key)
        let cancelled = exceptions.filter { $0.status == .cancelled }.compactMap(\.originalStart).filter { isWhole || $0.date >= key.date }
        // A cancelled occurrence is tied to its old start, so in the moved series it has to be excluded by date.
        var lines = isWhole ? master.recurrence : RecurrenceEditing.continued(master.recurrence, series: master.time, from: key)
        if let excluded = RecurrenceEditing.dates("EXDATE", cancelled) { lines.append(excluded) }

        var time = start
        if let new = patch.time {
            let shift = SeriesShift(series: master.time, from: current.time, to: new)
            time = shift.time(at: start.key)
            if patch.recurrence == nil { lines = try RecurrenceEditing.shifted(lines, series: start, by: shift) }
        }
        if isWhole {
            if patch.time != nil {
                patch.time = time
                // A mere change of length leaves the occurrences where they were, and the exceptions valid.
                if patch.recurrence == nil, time.key != master.time.key || time.recurrenceZone != master.time.recurrenceZone {
                    patch.recurrence = lines
                }
            } else if patch.recurrence?.isEmpty == false {
                // The server needs the zone of the start next to a rule.
                patch.time = master.time
            }
            return [.patch(.event(master.id), patch)] + edited(at: key, patch, after: .patch(.event(master.id), patch))
        }
        guard master.providerData != nil else { throw CalendarEditError.notLoadedYet }
        var next = master.copy()
        next.apply(patch)
        next.time = time
        next.recurrence = patch.recurrence ?? lines
        let addsConference = patch.conference == .add || (master.conferenceURL != nil && patch.conference != .remove)
        // In a series that starts at another time the exceptions have lost their places, as when all of it moves.
        let later = patch.time == nil ? exceptions.filter { $0.status != .cancelled && ($0.originalStart?.date ?? .distantPast) >= key.date } : []
        let carried = later.compactMap { exception -> CalendarWrite.Action? in
            guard let start = exception.originalStart, RecurrenceEditing.contains(start, time: next.time, lines: next.recurrence) else { return nil }
            var event = exception.following(master, to: next)
            if start == key { event.apply(patch.content) }
            var all = event.everything(in: next)
            all.restores = false
            return .patch(.occurrence(of: next.id, at: start), all)
        }
        return end(master, before: key) + [.insert(next, addsConference: addsConference)] + carried
    }

    /// The owner's answer to an invitation.
    /// - Parameters:
    ///   - comment: nil keeps the earlier one, an empty string clears it.
    ///   - now: exceptions that are over are not answered.
    package func answer(_ response: AttendeeResponse, comment: String?, at key: OccurrenceKey?, wholeSeries: Bool, now: Date) throws -> [CalendarWrite.Action] {
        func patch(_ event: RemoteEvent) -> EventPatch? {
            event.attendees.first(where: \.isSelf).map { me in
                var patch = EventPatch()
                patch.answer = .init(email: me.email, response: response, comment: comment ?? me.comment)
                return patch
            }
        }
        guard let key else {
            guard let event = main else { throw CalendarEditError.eventNotFound }
            guard let patch = patch(event) else { throw CalendarEditError.notInvited }
            return [.patch(.event(event.id), patch)]
        }
        guard let current = occurrence(at: key), current.status != .cancelled, let masterID = current.masterID else {
            throw CalendarEditError.eventNotFound
        }
        guard wholeSeries, let master = main, let whole = patch(master) else {
            guard let patch = patch(current) else { throw CalendarEditError.notInvited }
            return [.patch(.occurrence(of: masterID, at: key), patch)]
        }
        // A server may leave the exceptions as they are, so they are answered one by one. Those the owner has answered
        // differently from the series keep their answer, unless it is the very one being looked at.
        let old = master.myResponse
        let others = exceptions.compactMap { exception -> CalendarWrite.Action? in
            guard exception.status != .cancelled, let start = exception.originalStart, let mine = exception.myResponse, let patch = patch(exception),
                  start == key || (exception.time.interval(in: .current).end > now && (mine == old || mine == .needsAction)) else { return nil }
            return .patch(.occurrence(of: masterID, at: start), patch)
        }
        // The exceptions go first: undoing then ends with their own earlier answers.
        return others + [.patch(.event(master.id), whole)]
    }

    /// Whether the write leaves everything as it is.
    package func isAnswered(_ action: CalendarWrite.Action) -> Bool { inverse(of: action) { _ in false } == [action] }

    /// The first ordinary occurrence that is not over and every such exception, by start.
    package func upcoming(after now: Date, zone: TimeZone) -> [RemoteEvent] {
        func isAhead(_ time: EventTime) -> Bool { time.interval(in: zone).end > now }
        var found = exceptions.filter { $0.status != .cancelled && isAhead($0.time) }
        if let main, main.status != .cancelled {
            // A series that pauses for longer than this does not exist in practice.
            let window = DateInterval(start: max(now, main.time.interval(in: zone).start), duration: 800 * 86_400)
            let regular = main.recurrence.isEmpty ? [main.time] : Recurrence.occurrences(of: main.time, lines: main.recurrence, overlapping: window, displayZone: zone)
            if let next = regular.first(where: { isAhead($0) && exception(at: $0.key) == nil }) {
                found.append(main.recurrence.isEmpty ? main : plain(next.key, of: main))
            }
        }
        return found.sorted { $0.time.interval(in: zone).start < $1.time.interval(in: zone).start }
    }

    /// When a whole series is edited from an exception, the exception has to change as well, even where it differs
    /// from the series.
    private func edited(at key: OccurrenceKey, _ patch: EventPatch, after first: CalendarWrite.Action) -> [CalendarWrite.Action] {
        guard patch.content != EventPatch(), let master = main, exception(at: key) != nil else { return [] }
        var after = self
        after.apply(first)
        return after.exception(at: key) == nil ? [] : [.patch(.occurrence(of: master.id, at: key), patch.content)]
    }

    /// The writes that create this event or series in the calendar of another account.
    package func copy(to owner: EmailAddress) throws -> [CalendarWrite.Action] {
        guard let event = main else { throw CalendarEditError.eventNotFound }
        guard event.providerData != nil else { throw CalendarEditError.notLoadedYet }
        // The old owner took part as the calendar's owner, and now the new one does.
        func guests(_ event: RemoteEvent) -> [EventAttendee] {
            event.attendees.filter { !$0.isSelf }.map {
                var guest = $0
                guest.isSelf = guest.email.lowercased() == owner.email.lowercased()
                guest.isOrganizer = guest.isSelf
                return guest
            }
        }
        var copy = event.copy()
        copy.organizer = owner
        copy.attendees = guests(event)
        let exceptions = exceptions.map { var exception = $0; exception.attendees = guests($0); return exception }
        return [.insert(copy, addsConference: event.conferenceURL != nil)] + Self.recreate(exceptions, of: copy)
    }

    package func delete(at key: OccurrenceKey?, scope: RecurrenceScope) throws -> [CalendarWrite.Action] {
        guard let key else {
            guard let event = main else { throw CalendarEditError.eventNotFound }
            return [.delete(.event(event.id))]
        }
        guard let current = occurrence(at: key), current.status != .cancelled, let masterID = current.masterID else {
            throw CalendarEditError.eventNotFound
        }
        guard scope != .this, let master = main else { return [.delete(.occurrence(of: masterID, at: key))] }
        if scope == .all || key == master.time.key { return [.delete(.event(master.id))] }
        return end(master, before: key)
    }

    private func end(_ master: RemoteEvent, before key: OccurrenceKey) -> [CalendarWrite.Action] {
        // Exceptions after the end are cancelled one by one: a server may keep them although the rule no longer
        // reaches them.
        let later = exceptions.filter { $0.status != .cancelled }.compactMap(\.originalStart).filter { $0.date >= key.date }
        let ended = EventPatch(recurrence: RecurrenceEditing.ended(master.recurrence, series: master.time, before: key))
        return later.map { .delete(.occurrence(of: master.id, at: $0)) } + [.patch(.event(master.id), ended)]
    }
}

extension EventDraft {
    /// - Parameter organizer: the owner of the calendar.
    package func event(organizer: EmailAddress) throws -> RemoteEvent {
        RemoteEvent(id: .new(), title: title, location: location.flatMap { $0.isEmpty ? nil : $0 },
                    notes: notes.flatMap { $0.isEmpty ? nil : $0 }, time: try time.prepared(zone: nil), recurrence: recurrence,
                    organizer: organizer, attendees: try attendees.prepared(existing: []), isTransparent: isTransparent, providerData: "{}",
                    reminders: reminders.normalized)
    }
}

extension EventPatch {
    /// Without what makes sense only for a series.
    fileprivate var content: EventPatch {
        var patch = self
        patch.time = nil; patch.recurrence = nil; patch.conference = nil
        return patch
    }

    fileprivate func prepared(for event: RemoteEvent) throws -> EventPatch {
        var patch = self
        let zone: String? = if case let .timed(_, _, zone) = event.time { zone } else { nil }
        patch.time = try time?.prepared(zone: zone)
        patch.attendees = try attendees?.prepared(existing: event.attendees)
        patch.reminders = reminders?.normalized
        if patch.recurrence?.isEmpty == false, patch.time == nil, event.masterID == nil { patch.time = try event.time.prepared(zone: zone) }
        return patch
    }
}

extension EventTime {
    /// Checks the time and makes it one that every server stores exactly: whole seconds and a named zone.
    fileprivate func prepared(zone fallback: String?) throws -> EventTime {
        switch self {
        case let .allDay(start, end):
            guard end > start else { throw CalendarEditError.invalidTime }
            return self
        case let .timed(start, end, zone):
            guard end >= start else { throw CalendarEditError.invalidTime }
            let whole = { (date: Date) in Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)) }
            return .timed(start: whole(start), end: whole(end), timeZone: zone ?? fallback ?? TimeZone.current.identifier)
        }
    }
}

extension [EventAttendee] {
    /// Guests who were already there keep their answers.
    fileprivate func prepared(existing: [EventAttendee]) throws -> [EventAttendee] {
        var seen: Set<String> = []
        return try compactMap { guest in
            let email = guest.email.trimmingCharacters(in: .whitespacesAndNewlines)
            var known = existing.first { $0.email.lowercased() == email.lowercased() }
            guard known != nil || EmailAddress(email: email).isValid else { throw CalendarEditError.invalidGuest(guest.email) }
            guard seen.insert(email.lowercased()).inserted else { return nil }
            known?.isOptional = guest.isOptional
            return known ?? EventAttendee(email: email, name: guest.name, isOptional: guest.isOptional)
        }
    }
}
