import Foundation

extension FakeAttachment {
    /// The `invite.ics` that calendar servers attach to their letters about an event.
    /// - Parameter event: one without an `iCalUID` gets the same as in `FakeCalendarBackend`.
    public static func invitation(to event: RemoteEvent, method: ICalendar.Method = .request) -> FakeAttachment {
        func stamp(_ date: Date) -> String { date.formatted(.iso8601).filter { !"-:".contains($0) } }
        func day(_ day: CalendarDay) -> String { String(format: "%04d%02d%02d", day.year, day.month, day.day) }
        func text(_ value: String) -> String {
            value.replacing("\\", with: "\\\\").replacing(";", with: "\\;").replacing(",", with: "\\,").replacing("\n", with: "\\n")
        }
        func answer(_ response: AttendeeResponse) -> String { response == .needsAction ? "NEEDS-ACTION" : response.rawValue.uppercased() }

        let name = method.rawValue.uppercased()
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "METHOD:\(name)", "BEGIN:VEVENT",
                     "UID:\(event.iCalUID ?? "\((event.masterID ?? event.id).rawValue)@calendar.example")",
                     "SEQUENCE:\(event.sequence ?? 0)", "SUMMARY:\(text(event.title))"]
        switch event.time {
        case let .allDay(start, end): lines += ["DTSTART;VALUE=DATE:\(day(start))", "DTEND;VALUE=DATE:\(day(end))"]
        case let .timed(start, end, _): lines += ["DTSTART:\(stamp(start))", "DTEND:\(stamp(end))"]
        }
        switch event.originalStart {
        case let .day(start): lines.append("RECURRENCE-ID;VALUE=DATE:\(day(start))")
        case let .instant(start): lines.append("RECURRENCE-ID:\(stamp(start))")
        case nil: break
        }
        lines += event.recurrence
        if let location = event.location { lines.append("LOCATION:\(text(location))") }
        if let organizer = event.organizer { lines.append("ORGANIZER;CN=\"\(organizer.displayName)\":mailto:\(organizer.email)") }
        lines += event.attendees.map { "ATTENDEE;CN=\"\($0.displayName)\";PARTSTAT=\(answer($0.response)):mailto:\($0.email)" }
        // An answer has one guest, and the comment is theirs.
        if method == .reply || method == .counter, let comment = event.attendees.first?.comment { lines.append("COMMENT:\(text(comment))") }
        lines += ["END:VEVENT", "END:VCALENDAR", ""]
        return FakeAttachment(filename: "invite.ics", mimeType: "text/calendar; method=\(name)", data: Data(lines.joined(separator: "\r\n").utf8))
    }
}
