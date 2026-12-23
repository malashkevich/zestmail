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
            upsert(RemoteEvent(id: event.id, time: event.time, masterID: master, originalStart: key, status: .cancelled))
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
            guard event.status != .cancelled else { return event }
            // What the exception did not have of its own follows the series.
            var event = event
            if event.title == old.title { event.title = new.title }
            if event.location == old.location { event.location = new.location }
            if event.notes == old.notes { event.notes = new.notes }
            if event.attendees == old.attendees { event.attendees = new.attendees }
            if event.conferenceURL == old.conferenceURL { event.conferenceURL = new.conferenceURL }
            if event.isTransparent == old.isTransparent { event.isTransparent = new.isTransparent }
            return event
        }
    }

    // MARK: - Undoing

    /// The writes that bring back this state after `action` has been performed on it.
    /// - Parameter isOwn: the event was organized here, so it may be created anew. Someone else's can only be
    ///   restored.
    package func inverse(of action: CalendarWrite.Action, isOwn: (RemoteEvent) -> Bool) -> [CalendarWrite.Action] {
        switch action {
        case let .insert(event, _):
            return [.delete(.event(event.id))]
        case let .patch(target, patch):
            guard let event = find(target) else { return [] }
            if event.status == .cancelled { return [.delete(target)] }
            var after = self
            after.apply(action)
            let lost = event.masterID == nil ? exceptions.filter { exception in
                exception.originalStart.map { after.exception(at: $0) == nil } ?? false
            } : []
            return [.patch(target, event.values(replacedBy: patch))] + Self.recreate(lost, of: event.id)
        case let .delete(target):
            guard let event = find(target), event.status != .cancelled else { return [] }
            if event.masterID != nil || !isOwn(event) { return [.patch(target, event.everything)] }
            // The id of a deleted event stays taken.
            let copy = event.copy()
            return [.insert(copy, addsConference: event.conferenceURL != nil)] + Self.recreate(exceptions, of: copy.id)
        }
    }

    private static func recreate(_ exceptions: [RemoteEvent], of master: RemoteEventID) -> [CalendarWrite.Action] {
        exceptions.compactMap { event in
            guard let key = event.originalStart else { return nil }
            let target = CalendarWrite.Target.occurrence(of: master, at: key)
            return event.status == .cancelled ? .delete(target) : .patch(target, event.everything)
        }
    }
}

extension CalendarWrite.Action {
    /// The single event or the series the write belongs to. Not for a write that names an exception by its own id.
    package var root: RemoteEventID {
        switch self {
        case let .insert(event, _): event.id
        case let .patch(.event(id), _), let .delete(.event(id)): id
        case let .patch(.occurrence(master, _), _), let .delete(.occurrence(master, _)): master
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
        if patch.restores { status = .confirmed }
    }

    /// The present values of the fields `patch` changes.
    fileprivate func values(replacedBy patch: EventPatch) -> EventPatch {
        EventPatch(title: patch.title.map { _ in title }, location: patch.location.map { _ in location ?? "" },
                   notes: patch.notes.map { _ in notes ?? "" }, time: patch.time.map { _ in time },
                   recurrence: patch.recurrence.map { _ in recurrence }, attendees: patch.attendees.map { _ in attendees },
                   conference: patch.conference.flatMap {
                       switch $0 {
                       case .add: conferenceURL == nil ? .remove : nil
                       case .remove: conferenceURL == nil ? nil : .add
                       }
                   }, isTransparent: patch.isTransparent.map { _ in isTransparent })
    }

    /// Everything a restored event needs, in case the server does not remember it.
    fileprivate var everything: EventPatch {
        var patch = EventPatch(title: title, location: location ?? "", notes: notes ?? "", time: time,
                               recurrence: recurrence.isEmpty ? nil : recurrence, attendees: attendees, isTransparent: isTransparent)
        patch.restores = true
        return patch
    }

    /// The same event under a new id, without what only the server can give.
    func copy() -> RemoteEvent {
        var event = self
        event.id = .new()
        event.conferenceURL = nil; event.webURL = nil; event.updatedAt = nil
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
            return [.patch(.event(master.id), patch)]
        }
        var next = master.copy()
        next.apply(patch)
        next.time = time
        next.recurrence = patch.recurrence ?? lines
        let addsConference = patch.conference == .add || (master.conferenceURL != nil && patch.conference != .remove)
        return end(master, before: key) + [.insert(next, addsConference: addsConference)]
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
                    organizer: organizer, attendees: try attendees.prepared(existing: []), isTransparent: isTransparent)
    }
}

extension EventPatch {
    fileprivate func prepared(for event: RemoteEvent) throws -> EventPatch {
        var patch = self
        let zone: String? = if case let .timed(_, _, zone) = event.time { zone } else { nil }
        patch.time = try time?.prepared(zone: zone)
        patch.attendees = try attendees?.prepared(existing: event.attendees)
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
