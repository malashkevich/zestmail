import ZestAuth
import ZestCore
import Foundation

/// `CalendarBackend` on top of the Google Calendar API v3. Shares the account's tokens with `GmailBackend`.
///
/// Series are read as they are stored (a master with its rule, plus exceptions), not expanded by the server: the
/// app expands them itself, so the calendar works offline and far into the future.
public final class GoogleCalendarBackend: CalendarBackend {
    /// Retries on 429, 403 rate limits and 5xx.
    static let maxRetries = 3
    /// The largest page the API gives.
    static let pageSize = 2500
    /// How many calendars one free/busy request may name.
    static let freeBusyLimit = 50

    let tokens: TokenProvider
    let transport: any HTTPTransport
    let sleep: @Sendable (TimeInterval) async throws -> Void

    init(tokens: TokenProvider, transport: any HTTPTransport,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.tokens = tokens
        self.transport = transport
        self.sleep = sleep
    }

    public func listCalendars() async throws -> [RemoteCalendar] {
        var found: [RemoteCalendar] = []
        var page: String?
        repeat {
            var query = [("maxResults", "250")]
            if let page { query.append(("pageToken", page)) }
            let list: GoogleCalendarList = try await get("users/me/calendarList", query: query)
            found += (list.items ?? []).compactMap(GoogleCalendarMapper.calendar)
            page = list.nextPageToken
        } while page != nil
        return found
    }

    public func changes(in calendar: RemoteCalendarID, since cursor: SyncCursor?, from start: Date) async throws -> CalendarChanges {
        let path = "calendars/\(URLEncoding.escape(calendar.rawValue))/events"
        var base = [("maxResults", String(Self.pageSize))]
        if let cursor {
            base.append(("syncToken", String(decoding: cursor.rawValue, as: UTF8.self)))
        } else {
            // Cancelled occurrences of a series come without `showDeleted` too; deleted events are not needed in
            // a first load.
            base.append(("timeMin", start.formatted(.iso8601)))
        }
        var changes = CalendarChanges(nextCursor: cursor ?? SyncCursor(rawValue: Data()))
        var page: String?
        var token: String?
        repeat {
            let list: GoogleEventList
            do {
                list = try await get(path, query: base + (page.map { [("pageToken", $0)] } ?? []))
            } catch BackendError.server(status: 410, _) where cursor != nil {
                // The sync token is too old: start over.
                return CalendarChanges(nextCursor: cursor ?? SyncCursor(rawValue: Data()), resetRequired: true)
            }
            for item in list.items ?? [] {
                switch GoogleCalendarMapper.event(item) {
                case let .event(event): changes.upserts.append(event)
                case let .removed(id): changes.removals.append(id)
                case nil: continue
                }
            }
            page = list.nextPageToken
            token = list.nextSyncToken ?? token
        } while page != nil
        guard let token else {
            throw BackendError.server(status: 200, message: "Google Calendar returned no sync token")
        }
        changes.nextCursor = SyncCursor(rawValue: Data(token.utf8))
        return changes
    }

    public func events(withUID uid: String, in calendar: RemoteCalendarID) async throws -> [RemoteEvent] {
        let path = "calendars/\(URLEncoding.escape(calendar.rawValue))/events"
        var found: [RemoteEvent] = []
        var page: String?
        repeat {
            let list: GoogleEventList = try await get(path, query: [("iCalUID", uid)] + (page.map { [("pageToken", $0)] } ?? []))
            found += (list.items ?? []).compactMap(Self.event)
            page = list.nextPageToken
        } while page != nil
        return found
    }

    public func busyTimes(of addresses: [String], in window: DateInterval) async throws -> [String: GuestAvailability] {
        guard window.duration > 0 else { return Dictionary(addresses.map { ($0, .unknown) }, uniquingKeysWith: { $1 }) }
        var found: [String: GuestAvailability] = [:]
        let unique = Array(Set(addresses)).sorted()
        for start in stride(from: 0, to: unique.count, by: Self.freeBusyLimit) {
            let part = unique[start..<min(unique.count, start + Self.freeBusyLimit)]
            let body = try GoogleCalendarBody.freeBusy(Array(part), in: window)
            let reply: GoogleFreeBusy = try decode(try await send("freeBusy", query: [], method: "POST", body: body))
            let calendars = Dictionary((reply.calendars ?? [:]).map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
            for address in part { found[address] = GoogleCalendarMapper.availability(calendars[address.lowercased()]) }
        }
        return found
    }

    // MARK: - Writing

    public func apply(_ write: CalendarWrite, in calendar: RemoteCalendarID) async throws -> RemoteEvent? {
        let events = "calendars/\(URLEncoding.escape(calendar.rawValue))/events"
        // Without version 1 the server ignores everything about the video call.
        // The same for attachments.
        let query = [("conferenceDataVersion", "1"), ("sendUpdates", write.notify.rawValue), ("supportsAttachments", "true")]
        switch write.action {
        case let .insert(event, addsConference):
            let body = try GoogleCalendarBody.insert(event, conferenceRequest: addsConference ? write.requestID : nil)
            do {
                return Self.event(try decode(try await send(events, query: query, method: "POST", body: body)))
            } catch BackendError.server(status: 409, _) {
                // An earlier attempt got through, only its response was lost.
                return try await existing(event.id, in: events)
            }
        case let .restore(event, canCopy):
            // Undocumented, but a deleted event keeps its id and comes back when its status changes.
            let body = try GoogleCalendarBody.restore(event, all: canCopy)
            do {
                let path = "\(events)/\(URLEncoding.escape(event.id.rawValue))"
                guard let restored = Self.event(try decode(try await send(path, query: query, method: "PATCH", body: body))) else {
                    throw BackendError.notFound
                }
                return restored
            } catch BackendError.server(status: 410, _) {
                throw BackendError.notFound
            }
        case let .move(id, target):
            do {
                return Self.event(try decode(try await send("\(events)/\(URLEncoding.escape(id.rawValue))/move",
                                                            query: [("destination", target.rawValue), ("sendUpdates", write.notify.rawValue)], method: "POST")))
            } catch BackendError.notFound {
                // An earlier attempt may have moved it.
                return try await existing(id, in: "calendars/\(URLEncoding.escape(target.rawValue))/events")
            } catch BackendError.server(status: 410, _) {
                return try await existing(id, in: "calendars/\(URLEncoding.escape(target.rawValue))/events")
            }
        case .receive:
            return nil
        case let .patch(target, patch):
            let id = try await self.id(of: target, in: events)
            var mail: [JSONValue] = []
            if case .custom = patch.reminders, patch.providerData == nil {
                // The list of reminders is replaced whole, and the app does not know about those that come by mail.
                let now: GoogleEvent = try await get("\(events)/\(URLEncoding.escape(id))")
                mail = GoogleReminders.mail(in: now.reminders)
            }
            let body = try GoogleCalendarBody.patch(patch, conferenceRequest: write.requestID, mailReminders: mail)
            do {
                let saved: GoogleEvent = try decode(try await send("\(events)/\(URLEncoding.escape(id))", query: query, method: "PATCH", body: body))
                // Only one guest was sent, and the response may have no others either.
                if saved.attendeesOmitted == true { return try await existing(.init(id), in: events) }
                return Self.event(saved)
            } catch BackendError.server(status: 410, _) {
                throw BackendError.notFound
            }
        case let .delete(target):
            do {
                let id = try await self.id(of: target, in: events)
                _ = try await send("\(events)/\(URLEncoding.escape(id))", query: [("sendUpdates", write.notify.rawValue)], method: "DELETE")
            } catch BackendError.notFound {
                // Already gone.
            } catch BackendError.server(status: 410, _) {}
            return nil
        }
    }

    private func existing(_ id: RemoteEventID, in events: String) async throws -> RemoteEvent {
        guard let event = Self.event(try await get("\(events)/\(URLEncoding.escape(id.rawValue))")) else { throw BackendError.notFound }
        return event
    }

    private static func event(_ item: GoogleEvent) -> RemoteEvent? {
        if case let .event(event) = GoogleCalendarMapper.event(item) { event } else { nil }
    }

    /// The id to address an event by. The server names an occurrence of a series itself, so that one is looked up.
    private func id(of target: CalendarWrite.Target, in events: String) async throws -> String {
        guard case let .occurrence(master, key) = target else {
            if case let .event(id) = target { return id.rawValue }
            throw BackendError.notFound
        }
        let path = "\(events)/\(URLEncoding.escape(master.rawValue))/instances"
        let (start, day): (String, Date) = switch key {
        case let .day(day): (day.iso, day.start(in: .gmt))
        case let .instant(date): (date.formatted(.iso8601), date)
        }
        // The documentation does not give the format of `originalStart`, so if the filter finds nothing, look
        // through the days around the occurrence. Cancelled ones are needed too, to be restored.
        let around = [("timeMin", day.addingTimeInterval(-86_400).formatted(.iso8601)),
                      ("timeMax", day.addingTimeInterval(2 * 86_400).formatted(.iso8601))]
        for filter in [[("originalStart", start)], around] {
            let list: GoogleEventList
            do {
                list = try await get(path, query: filter + [("showDeleted", "true")])
            } catch BackendError.server(status: 400, _) where filter.count == 1 {
                continue
            }
            if let found = (list.items ?? []).first(where: { $0.originalStartTime.flatMap(GoogleCalendarMapper.key) == key }) {
                return found.id
            }
        }
        throw BackendError.notFound
    }

    // MARK: - HTTP

    func get<T: Decodable>(_ path: String, query: [(String, String)] = []) async throws -> T {
        try decode(try await send(path, query: query))
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let detail = (error as? DecodingError).map(GmailLog.describe) ?? GmailLog.name(error)
            GmailLog.failure("can't read \(T.self): \(detail)")
            throw BackendError.server(status: 200, message: "Unexpected response from Google Calendar")
        }
    }

    /// An authorized request: 401 → one token refresh and a retry; rate limits and 5xx → a retry with backoff.
    /// Writes are repeated too: an insert carries its id, and patches and deletions change nothing the second time.
    private func send(_ path: String, query: [(String, String)], method: String = "GET", body: Data? = nil) async throws -> Data {
        let url = URLEncoding.url(GoogleEndpoints.calendar + path, query: query)
        var token: String
        do { token = try await tokens.accessToken() } catch BackendError.offline { throw CalendarError.unreachable }
        var refreshed = false
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpMethod = method
            if let body {
                request.httpBody = body
                request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.send(request)
            } catch {
                // No connection was made, so the request cannot have been performed: the engine may still change it.
                let unsent: Set<URLError.Code> = [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                                                  .dataNotAllowed, .internationalRoamingOff]
                if let code = (error as? URLError)?.code, unsent.contains(code) { throw CalendarError.unreachable }
                throw mapTransportError(error)
            }
            let status = response.statusCode
            if (200..<300).contains(status) { return data }
            let envelope = try? JSONDecoder().decode(GmailErrorEnvelope.self, from: data)
            let message = envelope?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: status)
            let reasons = Set(((envelope?.error?.errors ?? []).map(\.reason) + (envelope?.error?.details ?? []).map(\.reason)).compactMap { $0 })
            let isRateLimit = status == 429 || (status == 403 && (envelope?.isRateLimit == true || reasons.contains("quotaExceeded")))

            switch status {
            case 401:
                if refreshed { throw BackendError.authenticationRequired }
                refreshed = true
                token = try await tokens.tokenRejected(token)
            case 403 where !reasons.isDisjoint(with: ["insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT"]):
                throw CalendarError.accessNotGranted
            case 403 where !reasons.isDisjoint(with: ["accessNotConfigured", "SERVICE_DISABLED"]):
                throw CalendarError.serviceUnavailable(message)
            case 404:
                throw BackendError.notFound
            case _ where isRateLimit || [500, 502, 503, 504].contains(status):
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                guard attempt < Self.maxRetries, (retryAfter ?? 0) <= GmailBackend.maxRetryWait else {
                    if status >= 500 { throw BackendError.server(status: status, message: message) }
                    throw BackendError.rateLimited(retryAfter: retryAfter)
                }
                let pause = retryAfter ?? min(32, pow(2, Double(attempt))) + Double.random(in: 0..<1)
                attempt += 1
                try await sleep(pause)
            default:
                throw BackendError.server(status: status, message: message)
            }
        }
    }
}

// MARK: - Wire format

/// Bodies of writes. Built by hand because a patch tells "leave as it is" (no key) from "clear" (null).
enum GoogleCalendarBody {
    static func insert(_ event: RemoteEvent, conferenceRequest: String?) throws -> Data {
        var body = GoogleCarried.object(event.providerData)
        body["id"] = event.id.rawValue
        body["summary"] = event.title
        body["start"] = moment(event.time, isEnd: false)
        body["end"] = moment(event.time, isEnd: true)
        body["transparency"] = transparency(event.isTransparent)
        if event.status == .tentative { body["status"] = "tentative" }
        body["location"] = event.location
        body["description"] = event.notes
        if !event.recurrence.isEmpty { body["recurrence"] = event.recurrence }
        if !event.attendees.isEmpty { body["attendees"] = event.attendees.map(attendee) }
        if let conferenceRequest { body["conferenceData"] = meet(conferenceRequest) }
        if let reminders = event.reminders { body["reminders"] = GoogleReminders.object(reminders, mail: GoogleReminders.mail(inCarried: event.providerData)) }
        return try encode(body)
    }

    /// - Parameter all: write every field, in case the server has not kept them. Someone else's event accepts only the
    ///   status.
    static func restore(_ event: RemoteEvent, all: Bool) throws -> Data {
        var body: [String: Any] = [:]
        if all {
            var patch = EventPatch(title: event.title, location: event.location ?? "", notes: event.notes ?? "", time: event.time,
                                   recurrence: event.recurrence, attendees: event.attendees, isTransparent: event.isTransparent, reminders: event.reminders)
            patch.providerData = event.providerData
            // The video call is left as it is: it is still the event's own.
            body = fields(patch, conferenceRequest: "", mailReminders: [])
        }
        body["status"] = event.status.rawValue
        return try encode(body)
    }

    /// - Parameter mailReminders: the event's reminders by mail, to be kept. Those in `patch.providerData` are kept anyway.
    static func patch(_ patch: EventPatch, conferenceRequest: String, mailReminders: [JSONValue] = []) throws -> Data {
        try encode(fields(patch, conferenceRequest: conferenceRequest, mailReminders: mailReminders))
    }

    static func freeBusy(_ addresses: [String], in window: DateInterval) throws -> Data {
        try encode(["timeMin": window.start.formatted(.iso8601), "timeMax": window.end.formatted(.iso8601), "items": addresses.map { ["id": $0] }])
    }

    private static func fields(_ patch: EventPatch, conferenceRequest: String, mailReminders: [JSONValue]) -> [String: Any] {
        var body = GoogleCarried.object(patch.providerData).filter { !GoogleCarried.immutable.contains($0.key) }
        body["summary"] = patch.title
        body["location"] = patch.location
        body["description"] = patch.notes
        if let time = patch.time {
            // An all-day event that gets a time has to lose its date, and the other way round.
            for (name, isEnd) in [("start", false), ("end", true)] {
                body[name] = ["date": NSNull(), "dateTime": NSNull(), "timeZone": NSNull()].merging(moment(time, isEnd: isEnd)) { $1 }
            }
        }
        body["recurrence"] = patch.recurrence
        body["attendees"] = patch.attendees?.map(attendee)
        if let answer = patch.answer {
            // Says that the list is not complete: without it the other guests would be removed.
            body["attendeesOmitted"] = true
            var me: [String: Any] = ["email": answer.email, "responseStatus": answer.response.rawValue]
            me["comment"] = answer.comment
            body["attendees"] = [me]
        }
        body["transparency"] = patch.isTransparent.map(transparency)
        switch patch.conference {
        case .add: body["conferenceData"] = meet(conferenceRequest)
        case .remove: body["conferenceData"] = NSNull()
        case nil: break
        }
        if let reminders = patch.reminders {
            body["reminders"] = GoogleReminders.object(reminders, mail: mailReminders + GoogleReminders.mail(inCarried: patch.providerData), clearing: true)
        }
        if patch.restores { body["status"] = "confirmed" }
        return body
    }

    private static func encode(_ body: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func moment(_ time: EventTime, isEnd: Bool) -> [String: Any] {
        switch time {
        case let .allDay(start, end):
            return ["date": (isEnd ? end : start).iso]
        case let .timed(start, end, zone):
            var value: [String: Any] = ["dateTime": (isEnd ? end : start).formatted(.iso8601)]
            value["timeZone"] = zone
            return value
        }
    }

    /// With the answer: the array replaces the server's whole, and a guest without one would be asked again.
    private static func attendee(_ guest: EventAttendee) -> [String: Any] {
        var value: [String: Any] = ["email": guest.email, "responseStatus": guest.response.rawValue]
        value["displayName"] = guest.name
        if guest.isOptional { value["optional"] = true }
        if guest.isResource { value["resource"] = true }
        value["comment"] = guest.comment
        return value
    }

    private static func transparency(_ isTransparent: Bool) -> String { isTransparent ? "transparent" : "opaque" }

    private static func meet(_ requestID: String) -> [String: Any] {
        ["createRequest": ["requestId": requestID, "conferenceSolutionKey": ["type": "hangoutsMeet"]] as [String: Any]]
    }
}

struct GoogleCalendarList: Decodable, Sendable {
    var items: [GoogleCalendarEntry]?
    var nextPageToken: String?
}

struct GoogleCalendarEntry: Decodable, Sendable {
    var id: String
    var summary: String?
    /// The name the user gave the calendar in their own list.
    var summaryOverride: String?
    var backgroundColor: String?
    var accessRole: String?
    var primary: Bool?
    var selected: Bool?
    var hidden: Bool?
    var deleted: Bool?
    var timeZone: String?
    var defaultReminders: [GoogleReminder]?
}

struct GoogleReminder: Decodable, Sendable {
    /// `popup` or `email`.
    var method: String?
    var minutes: Int?
}

struct GoogleFreeBusy: Decodable, Sendable {
    struct Period: Decodable, Sendable { var start: String?; var end: String? }
    struct Failure: Decodable, Sendable { var reason: String? }
    struct Entry: Decodable, Sendable { var busy: [Period]?; var errors: [Failure]? }
    var calendars: [String: Entry]?
}

struct GoogleEventList: Decodable, Sendable {
    var items: [GoogleEvent]?
    var nextPageToken: String?
    var nextSyncToken: String?
}

struct GoogleEvent: Decodable, Sendable {
    struct Moment: Decodable, Sendable {
        var date: String?
        var dateTime: String?
        var timeZone: String?
    }
    struct Person: Decodable, Sendable {
        var email: String?
        var displayName: String?
    }
    struct Attendee: Decodable, Sendable {
        var email: String?
        var displayName: String?
        var responseStatus: String?
        var organizer: Bool?
        var `self`: Bool?
        var optional: Bool?
        var resource: Bool?
        var comment: String?
    }
    struct Conference: Decodable, Sendable {
        struct EntryPoint: Decodable, Sendable { var entryPointType: String?; var uri: String? }
        var entryPoints: [EntryPoint]?
    }

    var id: String
    var status: String?
    var summary: String?
    var location: String?
    var description: String?
    var start: Moment?
    var end: Moment?
    var recurrence: [String]?
    var recurringEventId: String?
    var originalStartTime: Moment?
    var organizer: Person?
    var attendees: [Attendee]?
    var attendeesOmitted: Bool?
    var iCalUID: String?
    var sequence: Int?
    var hangoutLink: String?
    var conferenceData: Conference?
    var htmlLink: String?
    var transparency: String?
    var eventType: String?
    var updated: String?

    // Not shown, only carried over to copies.
    var visibility: JSONValue?
    var colorId: JSONValue?
    var reminders: JSONValue?
    var guestsCanModify: JSONValue?
    var guestsCanInviteOthers: JSONValue?
    var guestsCanSeeOtherGuests: JSONValue?
    var anyoneCanAddSelf: JSONValue?
    var attachments: JSONValue?
    var extendedProperties: JSONValue?
    var source: JSONValue?
    var focusTimeProperties: JSONValue?
    var outOfOfficeProperties: JSONValue?
    var birthdayProperties: JSONValue?
}

/// Any JSON, kept as it came.
enum JSONValue: Codable, Sendable, Equatable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

/// `reminders` of an event. The app shows only the notifications (`popup`); reminders by mail are kept as they are.
enum GoogleReminders {
    /// nil: the server says nothing about reminders.
    static func reminders(_ value: JSONValue?) -> EventReminders? {
        guard case let .object(fields) = value else { return nil }
        if fields["useDefault"] == .bool(true) { return .calendarDefault }
        return EventReminders.custom(overrides(fields, method: "popup").compactMap {
            guard case let .object(item) = $0, case let .number(minutes) = item["minutes"] else { return nil }
            return Int(exactly: minutes)
        }).normalized
    }

    static func mail(in value: JSONValue?) -> [JSONValue] {
        guard case let .object(fields) = value, fields["useDefault"] != .bool(true) else { return [] }
        return overrides(fields, method: "email")
    }

    static func mail(inCarried providerData: String?) -> [JSONValue] {
        struct Carried: Decodable { var reminders: JSONValue? }
        return mail(in: providerData.flatMap { try? JSONDecoder().decode(Carried.self, from: Data($0.utf8)) }?.reminders)
    }

    /// - Parameter clearing: the event may have a list of its own, which the server does not accept next to the default.
    static func object(_ reminders: EventReminders, mail: [JSONValue], clearing: Bool = false) -> [String: Any] {
        guard case let .custom(minutes) = reminders else {
            return clearing ? ["useDefault": true, "overrides": [Any]()] : ["useDefault": true]
        }
        let kept: [[String: Any]] = mail.compactMap {
            guard case let .object(item) = $0, case let .number(minutes) = item["minutes"] else { return nil }
            return ["method": "email", "minutes": Int(minutes)]
        }
        let all = minutes.map { ["method": "popup", "minutes": $0] as [String: Any] } + kept
        return ["useDefault": false, "overrides": Array(all.prefix(EventReminders.limit))]
    }

    private static func overrides(_ fields: [String: JSONValue], method: String) -> [JSONValue] {
        guard case let .array(items) = fields["overrides"] else { return [] }
        return items.filter { if case let .object(item) = $0 { item["method"] == .string(method) } else { false } }
    }
}

/// `RemoteEvent.providerData` of Google events: the properties the app does not model, as a JSON object.
enum GoogleCarried {
    /// Only an insert accepts them.
    static let immutable: Set<String> = ["eventType", "birthdayProperties"]

    static func text(_ item: GoogleEvent) -> String {
        var values: [String: JSONValue] = [:]
        values["visibility"] = item.visibility
        values["colorId"] = item.colorId
        values["reminders"] = item.reminders
        values["guestsCanModify"] = item.guestsCanModify
        values["guestsCanInviteOthers"] = item.guestsCanInviteOthers
        values["guestsCanSeeOtherGuests"] = item.guestsCanSeeOtherGuests
        values["anyoneCanAddSelf"] = item.anyoneCanAddSelf
        values["attachments"] = item.attachments.map(attachments)
        values["extendedProperties"] = item.extendedProperties
        values["source"] = item.source
        values["focusTimeProperties"] = item.focusTimeProperties
        values["outOfOfficeProperties"] = item.outOfOfficeProperties
        values["birthdayProperties"] = item.birthdayProperties
        // An event made from a message cannot be created, its copy is an ordinary one.
        if let type = item.eventType, type != "default", type != "fromGmail" { values["eventType"] = .string(type) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(values)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func object(_ text: String?) -> [String: Any] {
        text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
    }

    /// `fileId` is read-only.
    private static func attachments(_ value: JSONValue) -> JSONValue {
        guard case let .array(items) = value else { return value }
        return .array(items.map { item in
            guard case let .object(fields) = item else { return item }
            return .object(fields.filter { $0.key != "fileId" })
        })
    }
}

enum GoogleCalendarMapper {
    enum Mapped: Equatable {
        case event(RemoteEvent)
        case removed(RemoteEventID)
    }

    static func calendar(_ entry: GoogleCalendarEntry) -> RemoteCalendar? {
        guard entry.deleted != true, entry.hidden != true else { return nil }
        let name = [entry.summaryOverride, entry.summary].compactMap { $0 }.first { !$0.isEmpty } ?? entry.id
        return RemoteCalendar(id: .init(entry.id), name: name, colorHex: entry.backgroundColor,
                              isPrimary: entry.primary == true,
                              canEdit: entry.accessRole == "owner" || entry.accessRole == "writer",
                              isSelected: entry.selected == true, timeZone: entry.timeZone,
                              defaultReminders: EventReminders.normalized((entry.defaultReminders ?? []).filter { $0.method == "popup" }.compactMap(\.minutes)))
    }

    /// An error for one address (someone outside the organization, no such calendar) does not fail the rest.
    static func availability(_ entry: GoogleFreeBusy.Entry?) -> GuestAvailability {
        guard let entry, entry.errors?.isEmpty != false else { return .unknown }
        return .busy((entry.busy ?? []).compactMap { period in
            guard let start = period.start.flatMap(instant), let end = period.end.flatMap(instant), end > start else { return nil }
            return DateInterval(start: start, end: end)
        })
    }

    /// nil: nothing to show and nothing to remove (a working-location marker, an event without a time).
    static func event(_ item: GoogleEvent) -> Mapped? {
        let id = RemoteEventID(item.id)
        if item.status == "cancelled" {
            // A cancelled occurrence of a series has to be kept: it says the series skips that day.
            guard let master = item.recurringEventId, let original = item.originalStartTime.flatMap(key) else { return .removed(id) }
            let time: EventTime = switch original {
            case let .day(day): .allDay(start: day, end: day.adding(days: 1))
            case let .instant(date): .timed(start: date, end: date, timeZone: item.originalStartTime?.timeZone)
            }
            return .event(RemoteEvent(id: id, time: time, masterID: .init(master), originalStart: original, status: .cancelled,
                                      iCalUID: item.iCalUID, sequence: item.sequence))
        }
        // "Working from home" and the like are not events.
        guard item.eventType != "workingLocation", let time = time(start: item.start, end: item.end) else { return nil }
        let attendees = (item.attendees ?? []).compactMap { guest -> EventAttendee? in
            guard let email = guest.email, !email.isEmpty else { return nil }
            return EventAttendee(email: email, name: guest.displayName,
                                 response: guest.responseStatus.flatMap(AttendeeResponse.init) ?? .needsAction,
                                 isSelf: guest.`self` == true, isOrganizer: guest.organizer == true,
                                 isOptional: guest.optional == true, isResource: guest.resource == true,
                                 comment: guest.comment.flatMap { $0.isEmpty ? nil : $0 })
        }
        let video = item.conferenceData?.entryPoints?.first { $0.entryPointType == "video" }?.uri
        return .event(RemoteEvent(
            id: id, title: item.summary ?? "", location: item.location.flatMap { $0.isEmpty ? nil : $0 },
            notes: item.description.flatMap { $0.isEmpty ? nil : $0 }, time: time,
            recurrence: item.recurrence ?? [], masterID: item.recurringEventId.map { .init($0) },
            originalStart: item.originalStartTime.flatMap(key),
            status: item.status == "tentative" ? .tentative : .confirmed,
            organizer: item.organizer?.email.map { EmailAddress(name: item.organizer?.displayName, email: $0) },
            attendees: attendees, conferenceURL: item.hangoutLink ?? video, webURL: item.htmlLink,
            isTransparent: item.transparency == "transparent", updatedAt: item.updated.flatMap(instant),
            providerData: GoogleCarried.text(item), iCalUID: item.iCalUID, sequence: item.sequence,
            reminders: GoogleReminders.reminders(item.reminders)))
    }

    static func time(start: GoogleEvent.Moment?, end: GoogleEvent.Moment?) -> EventTime? {
        guard let start else { return nil }
        if let day = start.date.flatMap(CalendarDay.init(iso:)) {
            let last = end?.date.flatMap(CalendarDay.init(iso:)) ?? day.adding(days: 1)
            return .allDay(start: day, end: max(last, day.adding(days: 1)))
        }
        guard let from = start.dateTime.flatMap(instant) else { return nil }
        let to = end?.dateTime.flatMap(instant) ?? from
        return .timed(start: from, end: max(from, to), timeZone: start.timeZone)
    }

    static func key(_ moment: GoogleEvent.Moment) -> OccurrenceKey? {
        if let day = moment.date.flatMap(CalendarDay.init(iso:)) { return .day(day) }
        return moment.dateTime.flatMap(instant).map { .instant($0) }
    }

    /// RFC 3339, with or without fractions of a second.
    static func instant(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}
