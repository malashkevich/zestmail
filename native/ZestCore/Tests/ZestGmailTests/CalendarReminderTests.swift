import Foundation
import Testing
import ZestAuth
import ZestCore
@testable import ZestGmail

struct CalendarReminderTests {
    private let main = RemoteCalendarID("owner@example.com")
    private let start = try! Date("2026-12-22T09:00:00Z", strategy: .iso8601)
    private var hour: EventTime { .timed(start: start, end: start.addingTimeInterval(3600), timeZone: "Europe/Berlin") }

    private func make(_ handler: @escaping StubTransport.Handler) -> (GoogleCalendarBackend, StubTransport) {
        let transport = StubTransport(handler)
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport), store: InMemoryTokenStore(validTokens()),
                                     email: ownerEmail, initial: validTokens())
        return (GoogleCalendarBackend(tokens: provider, transport: transport, sleep: { _ in }), transport)
    }

    private func json(_ reminders: String?) -> String {
        #"{"id":"e1","summary":"A","start":{"dateTime":"2026-12-22T09:00:00Z"},"end":{"dateTime":"2026-12-22T10:00:00Z"}\#(reminders.map { #","reminders":"# + $0 } ?? "")}"#
    }

    private func event(_ reminders: String?) throws -> RemoteEvent {
        guard case let .event(event) = GoogleCalendarMapper.event(try JSONDecoder().decode(GoogleEvent.self, from: Data(json(reminders).utf8))) else { throw BackendError.notFound }
        return event
    }

    private func sentReminders(_ request: URLRequest) throws -> NSDictionary? {
        try (JSONSerialization.jsonObject(with: Data(request.bodyText.utf8)) as? NSDictionary)?["reminders"] as? NSDictionary
    }

    private let mixed = #"{"useDefault":false,"overrides":[{"method":"email","minutes":1440},{"method":"popup","minutes":30},{"method":"popup","minutes":5}]}"#

    @Test func onlyNotificationsAreRead() async throws {
        #expect(try event(#"{"useDefault":true}"#).reminders == .calendarDefault)
        #expect(try event(#"{"useDefault":false}"#).reminders == .off)
        #expect(try event(mixed).reminders == .custom([5, 30]))
        #expect(try event(#"{"useDefault":false,"overrides":[{"method":"email","minutes":10}]}"#).reminders == .off)
        #expect(try event(nil).reminders == nil)
        let (backend, _) = make { _ in
            .json(#"{"items":[{"id":"main","summary":"Main","defaultReminders":[{"method":"popup","minutes":30},{"method":"email","minutes":60},{"method":"popup","minutes":10}]},{"id":"b"}]}"#)
        }
        #expect(try await backend.listCalendars().map(\.defaultReminders) == [[10, 30], []])
    }

    @Test func insertsAndPatchesCarryThem() async throws {
        let reply = json(#"{"useDefault":true}"#)
        let (backend, transport) = make { _ in .json(reply) }
        func send(_ action: CalendarWrite.Action) async throws -> NSDictionary? {
            _ = try await backend.apply(CalendarWrite(action: action, requestID: "r1"), in: main)
            return try sentReminders(try #require(transport.requests.last))
        }
        let popup = { (minutes: Int) -> NSDictionary in ["method": "popup", "minutes": minutes] }
        for (reminders, expected) in [(EventReminders.calendarDefault, ["useDefault": true] as NSDictionary), (.off, ["useDefault": false, "overrides": [Any]()]),
                                      (.custom([5, 60]), ["useDefault": false, "overrides": [popup(5), popup(60)]])] {
            #expect(try await send(.insert(RemoteEvent(id: .init("e1"), time: hour, reminders: reminders), addsConference: false)) == expected)
        }
        #expect(transport.requests.count == 3)
        // The default has to clear the event's own list.
        #expect(try await send(.patch(.event(.init("e1")), EventPatch(reminders: .calendarDefault))) == ["useDefault": true, "overrides": [Any]()])
        #expect(transport.requests.count == 4)
        #expect(try await send(.patch(.event(.init("e1")), EventPatch(title: "B"))) == nil)
    }

    @Test func remindersByMailAreKept() async throws {
        let reply = json(mixed)
        let (backend, transport) = make { _ in .json(reply) }
        let mail: NSDictionary = ["method": "email", "minutes": 1440], popup: NSDictionary = ["method": "popup", "minutes": 15]
        _ = try await backend.apply(CalendarWrite(action: .patch(.event(.init("e1")), EventPatch(reminders: .custom([15])))), in: main)
        #expect(transport.requests.map(\.httpMethod) == ["GET", "PATCH"])
        #expect(try sentReminders(transport.requests[1]) == ["useDefault": false, "overrides": [popup, mail]])
        // A copy takes them from what was read with the event.
        var source = try event(mixed)
        source.reminders = .custom([15])
        for action in [CalendarWrite.Action.insert(source.copy(), addsConference: false), .restore(source, canCopy: true)] {
            _ = try await backend.apply(CalendarWrite(action: action), in: main)
            #expect(try sentReminders(try #require(transport.requests.last)) == ["useDefault": false, "overrides": [popup, mail]])
        }
    }

    @Test func busyTimesAreAskedForInPortions() async throws {
        let (backend, transport) = make { _ in
            .json("""
                {"kind":"calendar#freeBusy","calendars":{
                 "maya@northwind.example":{"busy":[{"start":"2026-12-22T09:00:00Z","end":"2026-12-22T10:00:00Z"},{"start":"2026-12-22T14:00:00+01:00","end":"2026-12-22T15:00:00+01:00"}]},
                 "jonas@northwind.example":{"busy":[]},
                 "x@elsewhere.example":{"errors":[{"domain":"global","reason":"notFound"}],"busy":[]}}}
                """)
        }
        let window = DateInterval(start: start, duration: 86_400)
        let found = try await backend.busyTimes(of: ["Maya@northwind.example", "jonas@northwind.example", "x@elsewhere.example", "missing@example.com"], in: window)
        #expect(found["Maya@northwind.example"] == .busy([DateInterval(start: start, duration: 3600), DateInterval(start: start.addingTimeInterval(4 * 3600), duration: 3600)]))
        #expect(found["jonas@northwind.example"] == .busy([]) && found["x@elsewhere.example"] == .unknown && found["missing@example.com"] == .unknown)
        let request = transport.requests[0]
        #expect(request.httpMethod == "POST" && request.path == "/calendar/v3/freeBusy")
        #expect(request.bodyText == #"{"items":[{"id":"Maya@northwind.example"},{"id":"jonas@northwind.example"},{"id":"missing@example.com"},{"id":"x@elsewhere.example"}],"timeMax":"2026-12-23T09:00:00Z","timeMin":"2026-12-22T09:00:00Z"}"#)
        // Addresses stay out of the log.
        #expect(HTTPLogEntry.target(request) == "POST calendar/freeBusy")

        #expect(try await backend.busyTimes(of: (0..<60).map { "p\($0)@example.com" }, in: window).count == 60)
        #expect(transport.requests.count == 3)
        #expect(try await backend.busyTimes(of: ["a@example.com"], in: DateInterval(start: start, duration: 0)) == ["a@example.com": .unknown])
        #expect(transport.requests.count == 3)
    }
}
