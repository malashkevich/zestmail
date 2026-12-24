import Foundation

/// A calendar "server" in memory: for tests and the demo mailbox. Tests change it as the outside world would.
public actor FakeCalendarBackend: CalendarBackend {
    private struct Entry {
        var event: RemoteEvent?
        /// What a deleted event was: it can be restored.
        var deleted: RemoteEvent?
        /// The server's change number at which the event was last written or deleted.
        var version: Int
    }

    private var calendars: [RemoteCalendar]
    private var events: [RemoteCalendarID: [RemoteEventID: Entry]] = [:]
    private var version = 0
    /// Cursors issued before this change number are stale.
    private var oldestCursor = 0
    private var failure: (any Error)?
    private var writeFailure: (any Error)?
    private var writeCondition: @Sendable (CalendarWrite) -> Bool = { _ in true }
    private var forgetsDeleted = false
    /// By address in lowercase.
    private var availability: [String: GuestAvailability] = [:]
    private let delay: Duration
    /// How many times `changes` was called.
    public private(set) var changeRequests = 0
    /// How many times `events(withUID:in:)` was called.
    public private(set) var lookups = 0
    /// The writes that were performed, in order.
    public private(set) var writes: [CalendarWrite] = []

    public init(calendars: [RemoteCalendar] = [], events: [RemoteCalendarID: [RemoteEvent]] = [:],
                availability: [String: GuestAvailability] = [:], delay: Duration = .zero) {
        self.calendars = calendars
        self.availability = Dictionary(availability.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
        self.delay = delay
        for (calendar, list) in events {
            self.events[calendar] = Dictionary(list.map { ($0.id, Entry(event: Self.complete($0), version: 0)) }, uniquingKeysWith: { $1 })
        }
    }

    private static func complete(_ event: RemoteEvent) -> RemoteEvent {
        var event = event
        event.providerData = event.providerData ?? "{}"
        event.iCalUID = event.iCalUID ?? "\((event.masterID ?? event.id).rawValue)@calendar.example"
        event.sequence = event.sequence ?? 0
        if event.status != .cancelled { event.reminders = event.reminders ?? .calendarDefault }
        return event
    }

    // MARK: - The outside world

    public func setCalendars(_ calendars: [RemoteCalendar]) { self.calendars = calendars }

    public func put(_ event: RemoteEvent, in calendar: RemoteCalendarID) {
        version += 1
        events[calendar, default: [:]][event.id] = Entry(event: Self.complete(event), version: version)
    }

    public func remove(_ id: RemoteEventID, from calendar: RemoteCalendarID) {
        version += 1
        let old = events[calendar]?[id]
        events[calendar, default: [:]][id] = Entry(event: nil, deleted: old?.event ?? old?.deleted, version: version)
    }

    /// Every cursor issued so far stops working.
    public func expireCursors() {
        version += 1
        oldestCursor = version
    }

    /// Every request fails with this error until nil is set.
    public func fail(with error: (any Error)?) { failure = error }

    /// The same for writes only: reading goes on working.
    /// - Parameter condition: which writes to refuse; all of them by default.
    public func failWrites(with error: (any Error)?, where condition: @escaping @Sendable (CalendarWrite) -> Bool = { _ in true }) {
        writeFailure = error
        writeCondition = condition
    }

    /// Deleted events cannot be restored any more.
    public func forgetDeleted(_ forgets: Bool = true) { forgetsDeleted = forgets }

    /// What `busyTimes` says about these people. Everyone else is `.unknown`.
    public func setAvailability(_ availability: [String: GuestAvailability]) {
        self.availability = Dictionary(availability.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
    }

    /// What the server has now, by id.
    public func events(in calendar: RemoteCalendarID) -> [RemoteEvent] {
        (events[calendar] ?? [:]).values.compactMap(\.event).sorted { $0.id.rawValue < $1.id.rawValue }
    }

    // MARK: - CalendarBackend

    public func listCalendars() async throws -> [RemoteCalendar] {
        try await pause()
        return calendars
    }

    public func changes(in calendar: RemoteCalendarID, since cursor: SyncCursor?, from start: Date) async throws -> CalendarChanges {
        changeRequests += 1
        try await pause()
        guard calendars.contains(where: { $0.id == calendar }) else { throw BackendError.notFound }
        let next = SyncCursor(rawValue: Data(String(version).utf8))
        let entries = events[calendar] ?? [:]
        guard let cursor else {
            let current = entries.values.compactMap(\.event).filter { event in
                !event.recurrence.isEmpty || event.time.interval(in: .gmt).end > start
            }
            return CalendarChanges(upserts: current.sorted { $0.id.rawValue < $1.id.rawValue }, nextCursor: next)
        }
        guard let since = Int(String(decoding: cursor.rawValue, as: UTF8.self)), since >= oldestCursor else {
            return CalendarChanges(nextCursor: next, resetRequired: true)
        }
        let changed = entries.filter { $0.value.version > since }
        return CalendarChanges(upserts: changed.values.compactMap(\.event).sorted { $0.id.rawValue < $1.id.rawValue },
                               removals: changed.filter { $0.value.event == nil }.keys.sorted { $0.rawValue < $1.rawValue },
                               nextCursor: next)
    }

    public func events(withUID uid: String, in calendar: RemoteCalendarID) async throws -> [RemoteEvent] {
        lookups += 1
        try await pause()
        guard calendars.contains(where: { $0.id == calendar }) else { throw BackendError.notFound }
        return events(in: calendar).filter { $0.iCalUID == uid }
    }

    public func busyTimes(of addresses: [String], in window: DateInterval) async throws -> [String: GuestAvailability] {
        try await pause()
        return Dictionary(addresses.map { address in
            guard case let .busy(times)? = availability[address.lowercased()] else { return (address, .unknown) }
            return (address, .busy(times.compactMap { $0.intersection(with: window) }.filter { $0.duration > 0 }))
        }, uniquingKeysWith: { $1 })
    }

    public func apply(_ write: CalendarWrite, in calendar: RemoteCalendarID) async throws -> RemoteEvent? {
        try await pause()
        if let writeFailure, writeCondition(write) { throw writeFailure }
        guard let info = calendars.first(where: { $0.id == calendar }) else { throw BackendError.notFound }
        guard info.canEdit else { throw BackendError.server(status: 403, message: "You need to have writer access to this calendar.") }

        if case let .move(id, target) = write.action { return try move(id, from: calendar, to: target, write) }
        if case .receive = write.action { return nil }
        let entries = events[calendar] ?? [:]
        let root = switch write.action {
        case let .patch(.event(id), _), let .delete(.event(id)): entries[id]?.event?.masterID ?? id
        default: write.action.root
        }
        let before = entries.values.compactMap(\.event).filter { $0.id == root || $0.masterID == root }
        var series = EventSeries(before)
        switch write.action {
        case let .insert(event, _):
            if entries[event.id] != nil {
                guard let existing = entries[event.id]?.event else { throw BackendError.notFound }
                return existing
            }
        case let .restore(event, _):
            guard entries[event.id]?.event != nil || (!forgetsDeleted && entries[event.id]?.deleted != nil) else { throw BackendError.notFound }
        case let .patch(.event(id), patch):
            guard let event = before.first(where: { $0.id == id }) else { throw BackendError.notFound }
            if patch.answer != nil, event.myResponse == nil { throw BackendError.server(status: 400, message: "Not a guest of this event.") }
        case let .patch(.occurrence(_, key), _):
            guard series.occurrence(at: key) != nil else { throw BackendError.notFound }
        case .delete, .move, .receive:
            break
        }
        series.apply(write.action)
        for index in series.events.indices {
            // The server names exceptions itself.
            let event = series.events[index]
            if EventSeries.isProvisional(event.id) {
                version += 1
                series.events[index].id = RemoteEventID("\(root.rawValue)_\(version)")
            }
        }
        let addsConference = switch write.action {
        case let .insert(_, adds): adds
        case let .patch(_, patch): patch.conference == .add
        case .restore, .delete, .move, .receive: false
        }
        let written: RemoteEventID? = switch write.action {
        case let .insert(event, _), let .restore(event, _): event.id
        case let .patch(.event(id), _): id
        case let .patch(.occurrence(_, key), _): series.exception(at: key)?.id
        case .delete, .move, .receive: nil
        }
        if addsConference, let index = series.events.firstIndex(where: { $0.id == written }) {
            series.events[index].conferenceURL = "https://meet.example/\(write.requestID.prefix(8).lowercased())"
        }
        for event in series.events where !before.contains(event) { put(event, in: calendar) }
        for event in before where !series.events.contains(where: { $0.id == event.id }) { remove(event.id, from: calendar) }
        writes.append(write)
        return series.events.first { $0.id == written }.map(Self.complete)
    }

    private func move(_ id: RemoteEventID, from source: RemoteCalendarID, to target: RemoteCalendarID, _ write: CalendarWrite) throws -> RemoteEvent {
        guard let info = calendars.first(where: { $0.id == target }) else { throw BackendError.notFound }
        guard info.canEdit else { throw BackendError.server(status: 403, message: "You need to have writer access to this calendar.") }
        guard let event = events[source]?[id]?.event else {
            guard let moved = events[target]?[id]?.event else { throw BackendError.notFound }
            return moved
        }
        for item in events(in: source) where item.id == id || item.masterID == id {
            put(item, in: target)
            remove(item.id, from: source)
        }
        writes.append(write)
        return event
    }

    private func pause() async throws {
        if delay > .zero { try await Task.sleep(for: delay) }
        if let failure { throw failure }
    }
}

extension FakeCalendarBackend {
    /// The meeting in the demo week that waits for an answer. The demo mailbox has a message about it.
    static func demoInvitation(to owner: EmailAddress, now: Date, zone: TimeZone) -> RemoteEvent {
        let today = CalendarDay(now, in: zone)
        let wednesday = today.adding(days: 2 - (CalendarDay.calendar(zone).component(.weekday, from: now) + 5) % 7)
        let start = wednesday.start(in: zone).addingTimeInterval(14 * 3600)
        let maya = EmailAddress(name: "Maya Chen", email: "maya@northwind.example")
        return RemoteEvent(id: .init("pricing"), title: "Pricing sync",
                           time: .timed(start: start, end: start.addingTimeInterval(45 * 60), timeZone: zone.identifier), organizer: maya,
                           attendees: [EventAttendee(email: owner.email, name: owner.name, isSelf: true),
                                       EventAttendee(email: maya.email, name: maya.name, response: .accepted)],
                           conferenceURL: "https://meet.example/pri-cing-syn")
    }

    /// A believable working week around `now` for the demo mailbox: a personal and a team calendar, a daily series
    /// with a moved and a cancelled occurrence, an invitation waiting for an answer, an all-day event.
    public static func demo(owner: EmailAddress, now: Date = Date(), zone: TimeZone = .current, delay: Duration = .zero) -> FakeCalendarBackend {
        let calendar = CalendarDay.calendar(zone)
        let today = CalendarDay(now, in: zone)
        // Monday of this week.
        let monday = today.adding(days: -((calendar.component(.weekday, from: now) + 5) % 7))
        func at(_ offset: Int, _ hour: Int, _ minute: Int = 0, minutes: Int) -> EventTime {
            let start = monday.adding(days: offset).start(in: zone).addingTimeInterval(TimeInterval(hour * 3600 + minute * 60))
            return .timed(start: start, end: start.addingTimeInterval(TimeInterval(minutes * 60)), timeZone: zone.identifier)
        }
        func guests(_ people: [(String, String, AttendeeResponse)], mine: AttendeeResponse) -> [EventAttendee] {
            [EventAttendee(email: owner.email, name: owner.name, response: mine, isSelf: true)]
                + people.map { EventAttendee(email: $0.1, name: $0.0, response: $0.2) }
        }
        let personal = RemoteCalendarID(owner.email)
        let team = RemoteCalendarID("team@group.calendar.example")
        let holidays = RemoteCalendarID("holidays@group.calendar.example")
        let standup = RemoteEventID("standup")
        let maya = EmailAddress(name: "Maya Chen", email: "maya@northwind.example")

        guard case let .timed(wednesday, _, _) = at(2, 9, 30, minutes: 15),
              case let .timed(friday, _, _) = at(4, 9, 30, minutes: 15) else { preconditionFailure() }
        let personalEvents = [
            RemoteEvent(id: standup, title: "Team standup", time: at(0, 9, 30, minutes: 15),
                        recurrence: ["RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"], organizer: owner,
                        conferenceURL: "https://meet.example/abc-defg-hij"),
            // Wednesday's standup starts an hour later; Friday's is cancelled.
            RemoteEvent(id: .init("standup-wed"), title: "Team standup", time: at(2, 10, 30, minutes: 15),
                        masterID: standup, originalStart: .instant(wednesday), organizer: owner,
                        conferenceURL: "https://meet.example/abc-defg-hij"),
            RemoteEvent(id: .init("standup-fri"), time: at(4, 9, 30, minutes: 15), masterID: standup,
                        originalStart: .instant(friday), status: .cancelled),
            RemoteEvent(id: .init("review"), title: "Design review: onboarding", location: "Room Lisbon",
                        notes: "Walk through the new first-run flow and agree on what ships in January.",
                        time: at(1, 11, minutes: 60), organizer: maya,
                        attendees: guests([("Maya Chen", maya.email, .accepted), ("Jonas Weber", "jonas@northwind.example", .tentative),
                                           ("Priya Nair", "priya@northwind.example", .needsAction)], mine: .accepted)),
            RemoteEvent(id: .init("lunch"), title: "Lunch with Sam", location: "Café Lumen", time: at(1, 13, minutes: 60)),
            demoInvitation(to: owner, now: now, zone: zone),
            RemoteEvent(id: .init("focus"), title: "Focus: quarterly plan", time: at(3, 10, minutes: 120), isTransparent: true,
                        reminders: .off),
            RemoteEvent(id: .init("one-on-one"), title: "1:1 with Jonas", time: at(3, 15, minutes: 30),
                        recurrence: ["RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=TH"], organizer: owner,
                        attendees: guests([("Jonas Weber", "jonas@northwind.example", .accepted)], mine: .accepted)),
            RemoteEvent(id: .init("dentist"), title: "Dentist", location: "Praça da Alegria 12", time: at(4, 16, 30, minutes: 45),
                        reminders: .custom([60, 1440])),
            RemoteEvent(id: .init("trip"), title: "Offsite in Porto",
                        time: .allDay(start: monday.adding(days: 7), end: monday.adding(days: 9))),
            // Next week, in the evening: out of the way of the others.
            RemoteEvent(id: .init("book-club"), title: "Встреча книжного клуба", location: "Библиотека на Садовой", time: at(9, 19, minutes: 90)),
        ]
        let teamEvents = [
            RemoteEvent(id: .init("demo"), title: "Sprint demo", time: at(4, 11, minutes: 60), organizer: maya,
                        conferenceURL: "https://meet.example/spr-intd-emo"),
            RemoteEvent(id: .init("release"), title: "Release 4.2", time: .allDay(start: monday.adding(days: 3), end: monday.adding(days: 4))),
            RemoteEvent(id: .init("planning"), title: "Sprint planning", time: at(0, 14, minutes: 90),
                        recurrence: ["RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO"], organizer: maya),
        ]
        let holidayEvents = [
            RemoteEvent(id: .init("new-year"), title: "New Year’s Day",
                        time: .allDay(start: CalendarDay(year: today.year, month: 1, day: 1), end: CalendarDay(year: today.year, month: 1, day: 2)),
                        recurrence: ["RRULE:FREQ=YEARLY"]),
        ]
        return FakeCalendarBackend(calendars: [
            RemoteCalendar(id: personal, name: owner.email, colorHex: "#4f7df0", isPrimary: true, canEdit: true, timeZone: zone.identifier,
                           defaultReminders: [10]),
            RemoteCalendar(id: team, name: "Product team", colorHex: "#e8833a", canEdit: true, timeZone: zone.identifier, defaultReminders: [10]),
            RemoteCalendar(id: holidays, name: "Holidays", colorHex: "#3d9a6a", canEdit: false, timeZone: zone.identifier),
        ], events: [personal: personalEvents, team: teamEvents, holidays: holidayEvents], availability: demoAvailability(monday: monday, zone: zone), delay: delay)
    }

    /// The working days of the people in the demo week, a year around it. The same every week, apart from the meetings
    /// with the owner. Other addresses cannot be looked up.
    private static func demoAvailability(monday: CalendarDay, zone: TimeZone) -> [String: GuestAvailability] {
        /// Day of the week from Monday, hour, minutes.
        let weeks: [String: [(day: Int, hour: Double, minutes: Double)]] = [
            "maya@northwind.example": [(0, 14, 90), (1, 9, 60), (1, 11, 60), (2, 10, 120), (2, 14, 45), (3, 13, 60), (4, 11, 60), (4, 15, 60)],
            "jonas@northwind.example": [(0, 10, 60), (1, 11, 60), (1, 15, 90), (2, 9, 60), (3, 11, 60), (3, 15, 30), (4, 13, 120)],
            "priya@northwind.example": [(0, 9, 180), (1, 11, 60), (2, 13, 60), (3, 9, 120), (3, 16, 60), (4, 10, 60)],
        ]
        return weeks.mapValues { week in
            .busy((-26...26).flatMap { number in
                week.map { item in
                    let start = monday.adding(days: number * 7 + item.day).start(in: zone).addingTimeInterval(item.hour * 3600)
                    return DateInterval(start: start, duration: item.minutes * 60)
                }
            })
        }
    }
}
