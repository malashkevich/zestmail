import Foundation
import Testing
import ZestAuth
import ZestCore
@testable import ZestGmail

struct CalendarTests {
    private let calendarURL = "https://www.googleapis.com/calendar/v3/"
    private let start = Date(timeIntervalSince1970: 1_780_000_000)

    private func make(sleeps: Recorder<TimeInterval> = Recorder(), _ handler: @escaping StubTransport.Handler) -> (GoogleCalendarBackend, StubTransport) {
        let transport = StubTransport(handler)
        let store = InMemoryTokenStore(validTokens())
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport), store: store,
                                     email: ownerEmail, initial: validTokens())
        return (GoogleCalendarBackend(tokens: provider, transport: transport, sleep: { sleeps.append($0) }), transport)
    }

    private func decode(_ json: String) throws -> GoogleCalendarMapper.Mapped? {
        GoogleCalendarMapper.event(try JSONDecoder().decode(GoogleEvent.self, from: Data(json.utf8)))
    }

    private func instant(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

    @Test func calendarsAreListedAcrossPagesWithoutHiddenOnes() async throws {
        let (backend, transport) = make { request in
            request.query("pageToken").isEmpty ? .json("""
                {"nextPageToken":"p2","items":[
                 {"id":"owner@example.com","summary":"owner@example.com","backgroundColor":"#9fe1e7","accessRole":"owner","primary":true,"selected":true,"timeZone":"Europe/Berlin"},
                 {"id":"team@group.calendar.google.com","summary":"Team","summaryOverride":"My team","backgroundColor":"#f83a22","accessRole":"writer","selected":true},
                 {"id":"gone@group.calendar.google.com","summary":"Gone","deleted":true}]}
                """) : .json("""
                {"items":[{"id":"holidays","summary":"Holidays","accessRole":"reader"},
                          {"id":"hidden","summary":"Hidden","accessRole":"reader","hidden":true}]}
                """)
        }
        let calendars = try await backend.listCalendars()
        #expect(calendars == [
            RemoteCalendar(id: .init("owner@example.com"), name: "owner@example.com", colorHex: "#9fe1e7", isPrimary: true,
                           canEdit: true, isSelected: true, timeZone: "Europe/Berlin"),
            RemoteCalendar(id: .init("team@group.calendar.google.com"), name: "My team", colorHex: "#f83a22", canEdit: true, isSelected: true),
            RemoteCalendar(id: .init("holidays"), name: "Holidays", canEdit: false, isSelected: false),
        ])
        #expect(transport.requests.map(\.path) == ["/calendar/v3/users/me/calendarList", "/calendar/v3/users/me/calendarList"])
        #expect(transport.requests[1].query("pageToken") == ["p2"])
        #expect(transport.requests[0].bearer == "Bearer old-access")
    }

    @Test func firstLoadReadsEveryPageFromTheStartDate() async throws {
        let (backend, transport) = make { request in
            request.query("pageToken").isEmpty
                ? .json(#"{"nextPageToken":"p2","items":[{"id":"a","status":"confirmed","summary":"A","start":{"dateTime":"2026-12-22T10:00:00+01:00","timeZone":"Europe/Berlin"},"end":{"dateTime":"2026-12-22T11:00:00+01:00","timeZone":"Europe/Berlin"}}]}"#)
                : .json(#"{"nextSyncToken":"token-1","items":[{"id":"b","status":"confirmed","start":{"date":"2026-12-24"},"end":{"date":"2026-12-26"}}]}"#)
        }
        let changes = try await backend.changes(in: .init("owner@example.com"), since: nil, from: start)
        #expect(changes.upserts.map(\.id.rawValue) == ["a", "b"])
        #expect(changes.upserts[0].time == .timed(start: instant("2026-12-22T09:00:00Z"), end: instant("2026-12-22T10:00:00Z"), timeZone: "Europe/Berlin"))
        #expect(changes.upserts[1].time == .allDay(start: CalendarDay(year: 2026, month: 12, day: 24), end: CalendarDay(year: 2026, month: 12, day: 26)))
        #expect(changes.nextCursor == SyncCursor(rawValue: Data("token-1".utf8)) && !changes.resetRequired)
        let first = transport.requests[0]
        #expect(first.url?.absoluteString.hasPrefix(calendarURL + "calendars/owner%40example.com/events?") == true)
        #expect(first.query("timeMin") == [start.formatted(.iso8601)] && first.query("maxResults") == ["2500"])
        #expect(first.query("syncToken").isEmpty && first.query("singleEvents").isEmpty)
        #expect(transport.requests[1].query("pageToken") == ["p2"] && transport.requests[1].query("timeMin") == first.query("timeMin"))
    }

    @Test func laterLoadsUseTheSyncTokenAndReportRemovals() async throws {
        let (backend, transport) = make { _ in
            .json("""
                {"nextSyncToken":"token-2","items":[
                 {"id":"gone","status":"cancelled"},
                 {"id":"series_20261225T090000Z","status":"cancelled","recurringEventId":"series","originalStartTime":{"dateTime":"2026-12-25T10:00:00+01:00","timeZone":"Europe/Berlin"}},
                 {"id":"home","status":"confirmed","eventType":"workingLocation","start":{"date":"2026-12-24"},"end":{"date":"2026-12-25"}}]}
                """)
        }
        let changes = try await backend.changes(in: .init("main"), since: SyncCursor(rawValue: Data("token-1".utf8)), from: start)
        #expect(changes.removals == [.init("gone")])
        #expect(changes.upserts.count == 1)
        #expect(changes.upserts[0].status == .cancelled && changes.upserts[0].masterID == .init("series"))
        #expect(changes.upserts[0].originalStart == .instant(instant("2026-12-25T09:00:00Z")))
        #expect(changes.nextCursor == SyncCursor(rawValue: Data("token-2".utf8)))
        #expect(transport.requests[0].query("syncToken") == ["token-1"] && transport.requests[0].query("timeMin").isEmpty)
    }

    @Test func aStaleSyncTokenAsksForAReset() async throws {
        let (backend, _) = make { _ in
            .json(#"{"error":{"code":410,"message":"Sync token is no longer valid, a full sync is required.","errors":[{"domain":"calendar","reason":"fullSyncRequired"}]}}"#, status: 410)
        }
        #expect(try await backend.changes(in: .init("main"), since: SyncCursor(rawValue: Data("old".utf8)), from: start).resetRequired)
    }

    @Test func refusalsAreTold() async throws {
        let replies: [(String, Int, any Error & Equatable)] = [
            (#"{"error":{"code":403,"message":"Request had insufficient authentication scopes.","errors":[{"domain":"global","reason":"insufficientPermissions"}],"status":"PERMISSION_DENIED","details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}"#, 403, CalendarError.accessNotGranted),
            (#"{"error":{"code":403,"message":"Google Calendar API has not been used in project 1 before or it is disabled.","errors":[{"domain":"usageLimits","reason":"accessNotConfigured"}],"status":"PERMISSION_DENIED"}}"#, 403,
             CalendarError.serviceUnavailable("Google Calendar API has not been used in project 1 before or it is disabled.")),
            (#"{"error":{"code":404,"message":"Not Found"}}"#, 404, BackendError.notFound),
            (#"{"error":{"code":400,"message":"Bad Request"}}"#, 400, BackendError.server(status: 400, message: "Bad Request")),
        ]
        for (body, status, expected) in replies {
            let (backend, _) = make { _ in .json(body, status: status) }
            do {
                _ = try await backend.listCalendars()
                Issue.record("no error for \(status)")
            } catch let error as CalendarError {
                #expect(error == expected as? CalendarError)
            } catch let error as BackendError {
                #expect(error == expected as? BackendError)
            }
        }
    }

    @Test func rateLimitsAndServerErrorsAreRetriedAndARejectedTokenIsRefreshed() async throws {
        let sleeps = Recorder<TimeInterval>()
        let calls = Recorder<String>()
        let (backend, transport) = make(sleeps: sleeps) { request in
            if request.url?.absoluteString == tokenURL { return refreshReply() }
            calls.append(request.bearer ?? "")
            switch calls.count {
            case 1: return .json(#"{"error":{"code":403,"errors":[{"reason":"rateLimitExceeded"}]}}"#, status: 403)
            case 2: return .json("{}", status: 503)
            case 3: return .json("{}", status: 401)
            default: return .json(#"{"items":[]}"#)
            }
        }
        #expect(try await backend.listCalendars().isEmpty)
        #expect(sleeps.count == 2)
        #expect(calls.all == ["Bearer old-access", "Bearer old-access", "Bearer old-access", "Bearer new-access"])
        #expect(transport.requests(to: tokenURL).count == 1)
    }

    @Test func eventsAreMapped() throws {
        let mapped = try decode("""
            {"id":"e1","status":"tentative","summary":"Pricing","location":"Room 1","description":"<b>Agenda</b>",
             "htmlLink":"https://www.google.com/calendar/event?eid=1","updated":"2026-12-20T08:15:30.123Z",
             "start":{"dateTime":"2026-12-22T10:00:00+01:00","timeZone":"Europe/Berlin"},
             "end":{"dateTime":"2026-12-22T10:45:00+01:00","timeZone":"Europe/Berlin"},
             "recurrence":["RRULE:FREQ=WEEKLY;BYDAY=TU"],"transparency":"transparent",
             "organizer":{"email":"maya@example.com","displayName":"Maya"},
             "attendees":[{"email":"maya@example.com","displayName":"Maya","organizer":true,"responseStatus":"accepted"},
                          {"email":"owner@example.com","self":true,"responseStatus":"needsAction","optional":true},
                          {"email":"room@resource.calendar.google.com","resource":true,"responseStatus":"accepted"},
                          {"displayName":"No address"}],
             "conferenceData":{"entryPoints":[{"entryPointType":"phone","uri":"tel:+1"},{"entryPointType":"video","uri":"https://zoom.example/j/1"}]}}
            """)
        guard case let .event(event) = mapped else { Issue.record("not an event"); return }
        #expect(event.title == "Pricing" && event.location == "Room 1" && event.notes == "<b>Agenda</b>")
        #expect(event.status == .tentative && event.isTransparent && event.recurrence == ["RRULE:FREQ=WEEKLY;BYDAY=TU"])
        #expect(event.organizer == EmailAddress(name: "Maya", email: "maya@example.com"))
        #expect(event.attendees.map(\.email) == ["maya@example.com", "owner@example.com", "room@resource.calendar.google.com"])
        #expect(event.attendees[0].isOrganizer && event.attendees[1].isOptional && event.attendees[2].isResource)
        #expect(event.myResponse == .needsAction)
        #expect(event.conferenceURL == "https://zoom.example/j/1" && event.webURL == "https://www.google.com/calendar/event?eid=1")
        #expect(event.updatedAt == instant("2026-12-20T08:15:30Z").addingTimeInterval(0.123))
    }

    @Test func oddEventsAreMapped() throws {
        // Meet wins over other entry points; an exception names what it replaces.
        guard case let .event(moved) = try decode("""
            {"id":"s_1","summary":"Moved","hangoutLink":"https://meet.google.com/abc","recurringEventId":"s",
             "originalStartTime":{"date":"2026-12-24"},"start":{"date":"2026-12-25"},"end":{"date":"2026-12-26"}}
            """) else { Issue.record("not an event"); return }
        #expect(moved.conferenceURL == "https://meet.google.com/abc" && moved.masterID == .init("s"))
        #expect(moved.originalStart == .day(CalendarDay(year: 2026, month: 12, day: 24)) && moved.myResponse == nil)
        // No end, or an end before the start.
        #expect(GoogleCalendarMapper.time(start: .init(date: "2026-12-25"), end: nil)
            == .allDay(start: CalendarDay(year: 2026, month: 12, day: 25), end: CalendarDay(year: 2026, month: 12, day: 26)))
        #expect(GoogleCalendarMapper.time(start: .init(dateTime: "2026-12-25T10:00:00Z"), end: .init(dateTime: "2026-12-25T09:00:00Z"))
            == .timed(start: instant("2026-12-25T10:00:00Z"), end: instant("2026-12-25T10:00:00Z"), timeZone: nil))
        #expect(try decode(#"{"id":"x","status":"confirmed"}"#) == nil)
        #expect(try decode(#"{"id":"x","status":"cancelled"}"#) == .removed(.init("x")))
    }

    @Test func signInAsksForCalendarAccess() {
        let url = OAuthClient(config: testConfig, transport: StubTransport { _ in .json("{}") })
            .authorizeURL(redirectURI: "http://127.0.0.1:1/", state: "s", challenge: "c")
        let scopes = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "scope" }?.value?.split(separator: " ").map(String.init)
        #expect(scopes == ["openid", "email", "profile", "https://www.googleapis.com/auth/gmail.modify",
                           "https://www.googleapis.com/auth/calendar.events",
                           "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
                           "https://www.googleapis.com/auth/calendar.freebusy",
                           "https://www.googleapis.com/auth/contacts.readonly",
                           "https://www.googleapis.com/auth/contacts.other.readonly",
                           "https://www.googleapis.com/auth/gmail.settings.basic"])
    }

    @Test func calendarIdsStayOutOfTheLog() {
        var request = URLRequest(url: URL(string: calendarURL + "calendars/owner%40example.com/events?maxResults=2500&syncToken=secret")!)
        request.httpMethod = "GET"
        #expect(HTTPLogEntry.target(request) == "GET calendar/calendars/…/events?maxResults=2500&syncToken=…")
        // Neither does the id of an event, which can hold one, or what follows a slash inside an id.
        request = URLRequest(url: URL(string: calendarURL + "calendars/a%2Fb%40example.com/events/_6gq3/instances?originalStart=x&showDeleted=true")!)
        #expect(HTTPLogEntry.target(request) == "GET calendar/calendars/…/events/…/instances?originalStart=…&showDeleted=true")
        request = URLRequest(url: URL(string: calendarURL + "calendars/a%40example.com/events/e1?sendUpdates=all")!)
        request.httpMethod = "PATCH"
        #expect(HTTPLogEntry.target(request) == "PATCH calendar/calendars/…/events/…?sendUpdates=all")
        #expect(HTTPLogEntry.target(URLRequest(url: URL(string: calendarURL + "users/me/calendarList")!)) == "GET calendar/users/me/calendarList")
    }
}
