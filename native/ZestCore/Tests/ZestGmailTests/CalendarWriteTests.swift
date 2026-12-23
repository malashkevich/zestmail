import Foundation
import Testing
import ZestAuth
import ZestCore
@testable import ZestGmail

struct CalendarWriteTests {
    private let main = RemoteCalendarID("owner@example.com")
    private let events = "/calendar/v3/calendars/owner@example.com/events"
    private let start = try! Date("2026-12-22T09:00:00Z", strategy: .iso8601)
    private let reply = #"{"id":"e1","status":"confirmed","summary":"Saved","hangoutLink":"https://meet.google.com/abc","start":{"dateTime":"2026-12-22T10:00:00+01:00","timeZone":"Europe/Berlin"},"end":{"dateTime":"2026-12-22T11:00:00+01:00","timeZone":"Europe/Berlin"}}"#

    private func make(_ handler: @escaping StubTransport.Handler) -> (GoogleCalendarBackend, StubTransport) {
        let transport = StubTransport(handler)
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport), store: InMemoryTokenStore(validTokens()),
                                     email: ownerEmail, initial: validTokens())
        return (GoogleCalendarBackend(tokens: provider, transport: transport, sleep: { _ in }), transport)
    }

    private func write(_ action: CalendarWrite.Action, notify: GuestNotification = .none) -> CalendarWrite {
        CalendarWrite(action: action, notify: notify, requestID: "r1")
    }

    private var hour: EventTime { .timed(start: start, end: start.addingTimeInterval(3600), timeZone: "Europe/Berlin") }

    @Test func insertSendsTheWholeEventWithAMeetRequest() async throws {
        let (backend, transport) = make { _ in .json(reply) }
        let event = RemoteEvent(id: .init("e1"), title: "Plan", location: "Room", notes: "Notes", time: hour, recurrence: ["RRULE:FREQ=DAILY"],
                                attendees: [EventAttendee(email: "ann@example.com"), EventAttendee(email: "bob@example.com", isOptional: true)],
                                isTransparent: true)
        let saved = try await backend.apply(write(.insert(event, addsConference: true), notify: .all), in: main)
        #expect(saved?.title == "Saved" && saved?.conferenceURL == "https://meet.google.com/abc")
        let request = transport.requests[0]
        #expect(request.httpMethod == "POST" && request.path == events)
        #expect(request.url?.absoluteString.contains("owner%40example.com") == true)
        #expect(request.query("sendUpdates") == ["all"] && request.query("conferenceDataVersion") == ["1"])
        #expect(request.bodyText == #"{"attendees":[{"email":"ann@example.com","responseStatus":"needsAction"},{"email":"bob@example.com","optional":true,"responseStatus":"needsAction"}],"conferenceData":{"createRequest":{"conferenceSolutionKey":{"type":"hangoutsMeet"},"requestId":"r1"}},"description":"Notes","end":{"dateTime":"2026-12-22T10:00:00Z","timeZone":"Europe/Berlin"},"id":"e1","location":"Room","recurrence":["RRULE:FREQ=DAILY"],"start":{"dateTime":"2026-12-22T09:00:00Z","timeZone":"Europe/Berlin"},"summary":"Plan","transparency":"transparent"}"#)
    }

    @Test func anAllDayInsertHasDatesOnly() async throws {
        let (backend, transport) = make { _ in .json(reply) }
        let day = CalendarDay(year: 2026, month: 12, day: 24)
        _ = try await backend.apply(write(.insert(RemoteEvent(id: .init("e1"), title: "Trip", time: .allDay(start: day, end: day.adding(days: 2))),
                                                  addsConference: false)), in: main)
        #expect(transport.requests[0].query("sendUpdates") == ["none"])
        #expect(transport.requests[0].bodyText == #"{"end":{"date":"2026-12-26"},"id":"e1","start":{"date":"2026-12-24"},"summary":"Trip","transparency":"opaque"}"#)
    }

    @Test func aRepeatedInsertReturnsTheExistingEvent() async throws {
        let (backend, transport) = make { $0.httpMethod == "POST" ? .json(#"{"error":{"code":409,"message":"exists"}}"#, status: 409) : .json(reply) }
        let saved = try await backend.apply(write(.insert(RemoteEvent(id: .init("e1"), time: hour), addsConference: false)), in: main)
        #expect(saved?.title == "Saved")
        #expect(transport.requests[1].httpMethod == "GET" && transport.requests[1].path == events + "/e1")
    }

    @Test func patchSendsOnlyWhatChanged() async throws {
        let (backend, transport) = make { _ in .json(reply) }
        let day = CalendarDay(year: 2026, month: 12, day: 24)
        let patches: [(EventPatch, String)] = [
            (EventPatch(title: "New", location: ""), #"{"location":"","summary":"New"}"#),
            // The other kind of time has to be cleared.
            (EventPatch(time: hour), #"{"end":{"date":null,"dateTime":"2026-12-22T10:00:00Z","timeZone":"Europe/Berlin"},"start":{"date":null,"dateTime":"2026-12-22T09:00:00Z","timeZone":"Europe/Berlin"}}"#),
            (EventPatch(time: .allDay(start: day, end: day.adding(days: 1))),
             #"{"end":{"date":"2026-12-25","dateTime":null,"timeZone":null},"start":{"date":"2026-12-24","dateTime":null,"timeZone":null}}"#),
            (EventPatch(recurrence: [], attendees: [EventAttendee(email: "ann@example.com", name: "Ann", response: .accepted)], isTransparent: false),
             #"{"attendees":[{"displayName":"Ann","email":"ann@example.com","responseStatus":"accepted"}],"recurrence":[],"transparency":"opaque"}"#),
            (EventPatch(conference: .add), #"{"conferenceData":{"createRequest":{"conferenceSolutionKey":{"type":"hangoutsMeet"},"requestId":"r1"}}}"#),
            (EventPatch(conference: .remove), #"{"conferenceData":null}"#),
        ]
        for (patch, body) in patches {
            _ = try await backend.apply(write(.patch(.event(.init("e1")), patch), notify: .all), in: main)
            let request = try #require(transport.requests.last)
            #expect(request.httpMethod == "PATCH" && request.path == events + "/e1" && request.bodyText == body)
            #expect(request.query("sendUpdates") == ["all"] && request.query("conferenceDataVersion") == ["1"])
        }
    }

    @Test func anOccurrenceIsFoundAmongTheInstances() async throws {
        let instance = #"{"items":[{"id":"s_other","originalStartTime":{"dateTime":"2026-12-21T10:00:00+01:00"}},{"id":"s_1","status":"cancelled","originalStartTime":{"dateTime":"2026-12-22T10:00:00+01:00"}}]}"#
        let (backend, transport) = make { $0.path.hasSuffix("/instances") ? .json(instance) : .json(reply) }
        _ = try await backend.apply(write(.patch(.occurrence(of: .init("s"), at: .instant(start)), EventPatch(title: "X"))), in: main)
        #expect(transport.requests.map(\.path) == [events + "/s/instances", events + "/s_1"])
        #expect(transport.requests[0].query("originalStart") == ["2026-12-22T09:00:00Z"] && transport.requests[0].query("showDeleted") == ["true"])
    }

    @Test func anOccurrenceTheFilterMissesIsLookedForByDate() async throws {
        let (backend, transport) = make { request in
            if !request.query("originalStart").isEmpty { return .json(#"{"items":[]}"#) }
            return request.path.hasSuffix("/instances") ? .json(#"{"items":[{"id":"s_2","originalStartTime":{"date":"2026-12-24"}}]}"#) : .json("", status: 204)
        }
        let key = OccurrenceKey.day(CalendarDay(year: 2026, month: 12, day: 24))
        #expect(try await backend.apply(write(.delete(.occurrence(of: .init("s"), at: key)), notify: .all), in: main) == nil)
        #expect(transport.requests[0].query("originalStart") == ["2026-12-24"])
        #expect(transport.requests[1].query("timeMin") == ["2026-12-23T00:00:00Z"] && transport.requests[1].query("timeMax") == ["2026-12-26T00:00:00Z"])
        #expect(transport.requests[2].httpMethod == "DELETE" && transport.requests[2].path == events + "/s_2")
        #expect(transport.requests[2].query("sendUpdates") == ["all"])
    }

    @Test func deletingWhatIsGoneSucceedsAndPatchingItDoesNot() async throws {
        for status in [404, 410] {
            let (backend, _) = make { _ in .json("{}", status: status) }
            #expect(try await backend.apply(write(.delete(.event(.init("e1")))), in: main) == nil)
            await #expect(throws: BackendError.notFound) {
                _ = try await backend.apply(write(.patch(.event(.init("e1")), EventPatch(title: "X"))), in: main)
            }
        }
    }
}
