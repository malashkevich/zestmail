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

    private func answer(_ response: AttendeeResponse, comment: String? = nil) throws -> EventPatch {
        let event = RemoteEvent(id: .init("e1"), time: hour, attendees: [EventAttendee(email: "ann@example.com"), EventAttendee(email: "owner@example.com", isSelf: true)])
        let action = try EventSeries([event]).answer(response, comment: comment, at: nil, wholeSeries: false, now: start)[0]
        guard case let .patch(_, patch) = action else { throw BackendError.notFound }
        return patch
    }

    @Test func anAnswerSendsOnlyTheOwnersEntry() async throws {
        let (backend, transport) = make { _ in .json(reply) }
        let bodies = [(try answer(.accepted), #"{"attendees":[{"email":"owner@example.com","responseStatus":"accepted"}],"attendeesOmitted":true}"#),
                      (try answer(.declined, comment: "On holiday"), #"{"attendees":[{"comment":"On holiday","email":"owner@example.com","responseStatus":"declined"}],"attendeesOmitted":true}"#),
                      (try answer(.tentative, comment: ""), #"{"attendees":[{"comment":"","email":"owner@example.com","responseStatus":"tentative"}],"attendeesOmitted":true}"#)]
        for (patch, body) in bodies {
            _ = try await backend.apply(write(.patch(.event(.init("e1")), patch), notify: .all), in: main)
            let request = try #require(transport.requests.last)
            #expect(request.httpMethod == "PATCH" && request.path == events + "/e1" && request.bodyText == body && request.query("sendUpdates") == ["all"])
        }
        #expect(transport.requests.count == 3)
    }

    @Test func anAnswerToOneOccurrenceGoesToItsInstance() async throws {
        let instance = #"{"items":[{"id":"s_1","originalStartTime":{"dateTime":"2026-12-22T10:00:00+01:00"}}]}"#
        let (backend, transport) = make { $0.path.hasSuffix("/instances") ? .json(instance) : .json(reply) }
        _ = try await backend.apply(write(.patch(.occurrence(of: .init("s"), at: .instant(start)), try answer(.declined))), in: main)
        #expect(transport.requests.map(\.path) == [events + "/s/instances", events + "/s_1"])
        #expect(transport.requests[1].bodyText == #"{"attendees":[{"email":"owner@example.com","responseStatus":"declined"}],"attendeesOmitted":true}"#)
    }

    /// Otherwise the other guests would disappear from the event until the next change.
    @Test func aResponseWithoutTheOtherGuestsIsReadAgain() async throws {
        let time = #""start":{"dateTime":"2026-12-22T09:00:00Z"},"end":{"dateTime":"2026-12-22T10:00:00Z"}"#
        let (backend, transport) = make { request in
            request.httpMethod == "PATCH"
                ? .json(#"{"id":"e1",\#(time),"attendeesOmitted":true,"attendees":[{"email":"owner@example.com","self":true,"responseStatus":"accepted"}]}"#)
                : .json(#"{"id":"e1",\#(time),"attendees":[{"email":"ann@example.com"},{"email":"owner@example.com","self":true,"responseStatus":"accepted","comment":"Fine"}]}"#)
        }
        let saved = try await backend.apply(write(.patch(.event(.init("e1")), try answer(.accepted))), in: main)
        #expect(saved?.attendees.map(\.comment) == [nil, "Fine"] && transport.requests.map(\.httpMethod) == ["PATCH", "GET"])
    }

    @Test func anEventIsLookedUpByItsUID() async throws {
        let (backend, transport) = make { request in
            request.query("pageToken").isEmpty
                ? .json(#"{"nextPageToken":"p2","items":[{"id":"s","iCalUID":"u@calendar.example","sequence":3,"recurrence":["RRULE:FREQ=DAILY"],"start":{"date":"2026-12-22"},"end":{"date":"2026-12-23"}}]}"#)
                : .json(#"{"items":[{"id":"s_1","status":"cancelled","recurringEventId":"s","originalStartTime":{"date":"2026-12-24"},"iCalUID":"u@calendar.example"},{"id":"gone","status":"cancelled"}]}"#)
        }
        let found = try await backend.events(withUID: "u@calendar.example", in: main)
        #expect(found.map(\.id.rawValue) == ["s", "s_1"] && found.map(\.iCalUID) == ["u@calendar.example", "u@calendar.example"] && found.map(\.sequence) == [3, nil])
        #expect(transport.requests.allSatisfy { $0.path == events && $0.query("iCalUID") == ["u@calendar.example"] })
        #expect(HTTPLogEntry.target(transport.requests[0]) == "GET calendar/calendars/…/events?iCalUID=…")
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

    /// Every property the app does not show, as Google returns it.
    private let carried = #""visibility":"private","colorId":"5","reminders":{"useDefault":false,"overrides":[{"method":"popup","minutes":15}]},"guestsCanModify":true,"guestsCanInviteOthers":false,"guestsCanSeeOtherGuests":false,"attachments":[{"fileId":"f1","fileUrl":"https://drive.example/f1","title":"Plan"}],"extendedProperties":{"private":{"k":"v"}}"#

    private func source(_ extra: String = "") throws -> RemoteEvent {
        let json = #"{"id":"e1","summary":"A","start":{"date":"2026-12-24"},"end":{"date":"2026-12-25"},\#(carried)\#(extra)}"#
        guard case let .event(event) = GoogleCalendarMapper.event(try JSONDecoder().decode(GoogleEvent.self, from: Data(json.utf8))) else { throw BackendError.notFound }
        return event
    }

    private func body(_ request: URLRequest) throws -> NSDictionary {
        let object = try JSONSerialization.jsonObject(with: Data(request.bodyText.utf8))
        return try #require(object as? NSDictionary)
    }

    private func expectCarried(_ body: NSDictionary, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(body["visibility"] as? String == "private" && body["colorId"] as? String == "5", sourceLocation: sourceLocation)
        #expect(body["reminders"] as? NSDictionary == ["useDefault": false, "overrides": [["method": "popup", "minutes": 15]]], sourceLocation: sourceLocation)
        #expect(body["guestsCanModify"] as? Bool == true && body["guestsCanInviteOthers"] as? Bool == false
            && body["guestsCanSeeOtherGuests"] as? Bool == false, sourceLocation: sourceLocation)
        // `fileId` is read-only.
        #expect(body["attachments"] as? NSArray == [["fileUrl": "https://drive.example/f1", "title": "Plan"]], sourceLocation: sourceLocation)
        #expect(body["extendedProperties"] as? NSDictionary == ["private": ["k": "v"]], sourceLocation: sourceLocation)
    }

    @Test func aSplitCarriesEverythingToTheNewSeries() async throws {
        let (backend, transport) = make { _ in .json(reply) }
        var master = try source(#","eventType":"outOfOffice","outOfOfficeProperties":{"declineMessage":"Away"}"#)
        master.recurrence = ["RRULE:FREQ=DAILY"]
        let day = CalendarDay(year: 2026, month: 12, day: 26)
        for action in try EventSeries([master]).update(EventPatch(title: "B"), at: .day(day), scope: .following) {
            _ = try await backend.apply(write(action), in: main)
        }
        #expect(transport.requests.map(\.httpMethod) == ["PATCH", "POST"])
        // Ending the old series touches nothing else.
        #expect(transport.requests[0].bodyText == #"{"recurrence":["RRULE:FREQ=DAILY;UNTIL=20261225"]}"#)
        let inserted = try body(transport.requests[1])
        expectCarried(inserted)
        #expect(inserted["summary"] as? String == "B" && inserted["eventType"] as? String == "outOfOffice")
        #expect(inserted["outOfOfficeProperties"] as? NSDictionary == ["declineMessage": "Away"])
        #expect(transport.requests[1].query("supportsAttachments") == ["true"])
    }

    @Test func undoOfADeletionRestoresOrCopiesEverything() async throws {
        let (backend, transport) = make { _ in .json(reply) }
        let event = try source(#","eventType":"focusTime""#)
        let series = EventSeries([event])
        for isOwn in [true, false] {
            for action in series.inverse(of: .delete(.event(event.id)), isOwn: { _ in isOwn }) { _ = try await backend.apply(write(action), in: main) }
        }
        #expect(transport.requests.map(\.httpMethod) == ["PATCH", "PATCH"] && transport.requests.allSatisfy { $0.path == events + "/e1" })
        let restored = try body(transport.requests[0])
        expectCarried(restored)
        // The type cannot be changed, and the video call is left alone.
        #expect(restored["status"] as? String == "confirmed" && restored["eventType"] == nil && restored["conferenceData"] == nil)
        #expect(transport.requests[1].bodyText == #"{"status":"confirmed"}"#)

        _ = try await backend.apply(write(.insert(event.copy(), addsConference: false)), in: main)
        let copy = try body(transport.requests[2])
        expectCarried(copy)
        #expect(copy["eventType"] as? String == "focusTime" && copy["id"] as? String != "e1")
    }

    @Test func aRestoreThatDoesNotWorkIsAnError() async throws {
        for reply in [StubTransport.Reply.json(#"{"id":"e1","status":"cancelled"}"#), .json("{}", status: 410), .json("{}", status: 404)] {
            let (backend, _) = make { _ in reply }
            await #expect(throws: BackendError.notFound) {
                _ = try await backend.apply(write(.restore(RemoteEvent(id: .init("e1"), time: hour), canCopy: true)), in: main)
            }
        }
    }

    @Test func aMoveNamesItsDestinationAndCanBeRepeated() async throws {
        let (backend, transport) = make { _ in .json(reply) }
        let move = write(.move(.init("e1"), to: .init("team@example.com")), notify: .all)
        #expect(try await backend.apply(move, in: main)?.id == .init("e1"))
        #expect(transport.requests[0].httpMethod == "POST" && transport.requests[0].path == events + "/e1/move" && transport.requests[0].httpBody == nil)
        #expect(transport.requests[0].query("destination") == ["team@example.com"] && transport.requests[0].query("sendUpdates") == ["all"])
        #expect(HTTPLogEntry.target(transport.requests[0]) == "POST calendar/calendars/…/events/…/move?destination=…&sendUpdates=all")

        let (repeated, log) = make { $0.path.hasSuffix("/move") ? .json("{}", status: 404) : .json(reply) }
        #expect(try await repeated.apply(move, in: main)?.id == .init("e1"))
        #expect(log.requests[1].httpMethod == "GET" && log.requests[1].path == "/calendar/v3/calendars/team@example.com/events/e1")
    }

    @Test func aRequestThatNeverLeftIsToldApart() async throws {
        let (disconnected, _) = make { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: CalendarError.unreachable) { try await disconnected.listCalendars() }
        let (interrupted, _) = make { _ in throw URLError(.networkConnectionLost) }
        await #expect(throws: BackendError.offline) { try await interrupted.listCalendars() }
    }
}
