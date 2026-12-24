import Foundation

/// An iCalendar object (RFC 5545), as invitations carry it (RFC 5546). Tolerant: what cannot be read is left out.
public struct ICalendar: Sendable, Equatable {
    /// What the sender wants done with the events.
    public enum Method: String, Sendable {
        /// An invitation, or a new version of one.
        case request
        /// The event, or the occurrences given, will not take place.
        case cancel
        /// A guest's answer: `events` has the guest with their response.
        case reply
        /// A guest proposes another time: `events` has the proposed one.
        case counter
        /// Just an event, without anyone being asked: also anything without a method.
        case publish
        /// Any other method.
        case other
    }

    public var method: Method
    /// The events that can be read, in the order of the text; never empty. Their `iCalUID` is always set. `id` is the
    /// UID too, or, for one occurrence of a series (RECURRENCE-ID), something made from it; `masterID` and
    /// `originalStart` are set then. Nobody is marked as `isSelf`: the text does not say whom it was sent to.
    public var events: [RemoteEvent]
    /// The addresses, in lowercase, of the guests who are asked to answer (RSVP=TRUE).
    public var repliesRequested: Set<String>

    /// nil: there is no readable event in the text. An event without a UID or any time counts as unreadable.
    /// - Parameter floatingZone: the zone of times that do not name one.
    public init?(parsing text: String, floatingZone: TimeZone = .current) {
        let roots = ICalComponent.parse(text)
        let calendars = roots.filter { $0.name == "VCALENDAR" }
        let components = calendars.flatMap(\.children)
        var reader = ICalReader(zones: ICalZones(components.filter { $0.name == "VTIMEZONE" }, floating: floatingZone))
        let name = calendars.lazy.compactMap { $0.first("METHOD")?.value }.first?.trimmingCharacters(in: .whitespaces).lowercased()
        method = name.map { Method(rawValue: $0) ?? .other } ?? .publish
        events = []
        for component in components where component.name == "VEVENT" {
            if let event = reader.event(component, method: method) { events.append(event) }
        }
        repliesRequested = reader.repliesRequested
        if events.isEmpty { return nil }
    }
}

// MARK: - Lines and components

private struct ICalProperty {
    var name: String
    /// Names in uppercase, values without the quotes.
    var parameters: [String: String] = [:]
    var value: String

    /// `NAME;PARAM=value;PARAM="quoted: value":the value`
    init?(_ line: Substring) {
        var parts: [Substring] = []
        var isQuoted = false
        var start = line.startIndex
        var colon: Substring.Index?
        for index in line.indices {
            switch line[index] {
            case "\"": isQuoted.toggle()
            case ";" where !isQuoted:
                parts.append(line[start..<index])
                start = line.index(after: index)
            case ":" where !isQuoted:
                parts.append(line[start..<index])
                colon = index
            default: break
            }
            if colon != nil { break }
        }
        guard let colon, let name = parts.first, !name.isEmpty else { return nil }
        self.name = name.uppercased()
        value = String(line[line.index(after: colon)...])
        for part in parts.dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            // RFC 6868: a caret escapes what a parameter cannot contain.
            parameters[pair[0].uppercased()] = pair[1].filter { $0 != "\"" }
                .replacingOccurrences(of: "^n", with: "\n").replacingOccurrences(of: "^'", with: "\"").replacingOccurrences(of: "^^", with: "^")
        }
    }

    /// The value of a text property without its escapes; nil if it is blank.
    var text: String? {
        var result = ""
        var isEscaped = false
        for character in value {
            if isEscaped {
                result.append(character == "n" || character == "N" ? "\n" : character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else {
                result.append(character)
            }
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The address of ORGANIZER or ATTENDEE.
    var address: String? {
        var address = value.trimmingCharacters(in: .whitespaces)
        if address.lowercased().hasPrefix("mailto:") { address = String(address.dropFirst(7)) }
        else if let email = parameters["EMAIL"] { address = email }
        return address.contains("@") ? address : nil
    }

    var personName: String? {
        let name = parameters["CN"]?.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "'")))
        return name?.isEmpty == false ? name : nil
    }
}

private struct ICalComponent {
    var name: String
    var properties: [ICalProperty] = []
    var children: [ICalComponent] = []

    func first(_ name: String) -> ICalProperty? { properties.first { $0.name == name } }
    func all(_ name: String) -> [ICalProperty] { properties.filter { $0.name == name } }

    /// Components that were not closed end with the text.
    static func parse(_ text: String) -> [ICalComponent] {
        let unfolded = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n ", with: "").replacingOccurrences(of: "\n\t", with: "")
        var stack = [ICalComponent(name: "")]
        func close(_ stack: inout [ICalComponent]) {
            let done = stack.removeLast()
            stack[stack.count - 1].children.append(done)
        }
        for line in unfolded.split(separator: "\n") {
            guard let property = ICalProperty(line) else { continue }
            let name = property.value.trimmingCharacters(in: .whitespaces).uppercased()
            switch property.name {
            case "BEGIN":
                // Nothing real is nested deeper than an alarm.
                guard stack.count < 16 else { continue }
                stack.append(ICalComponent(name: name))
            case "END":
                guard let index = stack.lastIndex(where: { $0.name == name }), index > 0 else { continue }
                while stack.count > index { close(&stack) }
            default:
                stack[stack.count - 1].properties.append(property)
            }
        }
        while stack.count > 1 { close(&stack) }
        return stack[0].children
    }
}

// MARK: - Time zones

private struct ICalZones {
    /// A clock change of a VTIMEZONE: from this moment of the year the offset is `offset`.
    private struct Onset {
        var first: DateComponents
        var rule: RecurrenceRule?
        var offset: Int
    }

    private var known: [String: String] = [:]
    private var described: [String: [Onset]] = [:]
    let floating: TimeZone

    init(_ components: [ICalComponent], floating: TimeZone) {
        self.floating = floating
        for component in components {
            guard let id = component.first("TZID")?.value else { continue }
            known[id] = Self.system(id) ?? component.first("X-LIC-LOCATION").flatMap { Self.system($0.value) }
            described[id] = component.children.compactMap { child in
                guard let offset = child.first("TZOFFSETTO").flatMap({ Self.offset($0.value) }),
                      let start = child.first("DTSTART").flatMap({ ICalDate.instant($0.value, zone: .gmt) }) else { return nil }
                return Onset(first: CalendarDay.calendar(.gmt).dateComponents([.year, .month, .day, .hour, .minute, .second], from: start),
                             rule: child.first("RRULE").flatMap { RecurrenceRule(parsing: $0.value) }, offset: offset)
            }
        }
    }

    /// The zone for a local time, and its name if it is one of the system's.
    func zone(_ id: String?, at local: String) -> (zone: TimeZone, name: String?) {
        guard let id else { return (floating, floating.identifier) }
        if let name = known[id] ?? Self.system(id), let zone = TimeZone(identifier: name) { return (zone, name) }
        // A zone of the sender's own making: only its description tells the offset.
        guard let onsets = described[id], !onsets.isEmpty, let date = ICalDate.instant(local, zone: .gmt) else { return (floating, floating.identifier) }
        let year = CalendarDay(date, in: .gmt).year
        let changes = onsets.flatMap { onset in [year - 1, year].compactMap { Self.moment(onset, in: $0).map { ($0, onset.offset) } } }
        let offset = changes.filter { $0.0 <= date }.max { $0.0 < $1.0 }?.1 ?? onsets[0].offset
        return (TimeZone(secondsFromGMT: offset) ?? floating, nil)
    }

    private static func moment(_ onset: Onset, in year: Int) -> Date? {
        let calendar = CalendarDay.calendar(.gmt)
        var parts = onset.first
        guard let first = parts.year, first <= year else { return nil }
        // A change without a rule happened once and holds from then on.
        guard let rule = onset.rule else { return calendar.date(from: parts) }
        parts.year = year
        if let month = rule.byMonth.first { parts.month = month }
        guard let day = rule.byDay.first else { return calendar.date(from: parts) }
        parts.weekday = day.weekday
        parts.weekdayOrdinal = day.ordinal ?? 1
        parts.day = nil
        return calendar.date(from: parts)
    }

    private static func system(_ id: String) -> String? {
        let id = id.trimmingCharacters(in: .whitespaces)
        if let name = WindowsTimeZones.identifier(id) { return name }
        if id.lowercased() == "tzone://microsoft/utc" { return "UTC" }
        // Some prefix the name: /vendor.example/2024a/Europe/Berlin. Abbreviations are too ambiguous to be trusted.
        var parts = id.split(separator: "/")
        while !parts.isEmpty {
            let name = parts.joined(separator: "/")
            if name.contains("/") || ["UTC", "GMT"].contains(name), TimeZone(identifier: name) != nil { return name }
            parts.removeFirst()
        }
        return nil
    }

    /// `+0100`, `-033000`.
    private static func offset(_ text: String) -> Int? {
        let text = text.trimmingCharacters(in: .whitespaces)
        let digits = text.drop { $0 == "+" || $0 == "-" }
        guard digits.count == 4 || digits.count == 6, let value = Int(digits) else { return nil }
        let full = digits.count == 4 ? value * 100 : value
        let seconds = full / 10000 * 3600 + full / 100 % 100 * 60 + full % 100
        return text.hasPrefix("-") ? -seconds : seconds
    }
}

// MARK: - Events

private struct ICalReader {
    let zones: ICalZones
    var repliesRequested: Set<String> = []

    init(zones: ICalZones) { self.zones = zones }

    mutating func event(_ component: ICalComponent, method: ICalendar.Method) -> RemoteEvent? {
        guard let uid = component.first("UID")?.value.trimmingCharacters(in: .whitespaces), !uid.isEmpty else { return nil }
        let original = component.first("RECURRENCE-ID").flatMap { moments($0).first }
        // A cancellation or a reply may name only the occurrence.
        guard let start = component.first("DTSTART").flatMap({ moments($0).first }) ?? original else { return nil }
        let time = time(from: start, component)

        let organizer = component.first("ORGANIZER").flatMap { property in
            property.address.map { EmailAddress(name: property.personName, email: $0) }
        }
        var attendees = component.all("ATTENDEE").compactMap { attendee($0, organizer: organizer) }
        if method == .reply || method == .counter, attendees.count == 1, attendees[0].comment == nil {
            attendees[0].comment = component.first("COMMENT")?.text
        }
        let status: EventStatus = switch component.first("STATUS")?.value.trimmingCharacters(in: .whitespaces).uppercased() {
        case "CANCELLED": .cancelled
        case "TENTATIVE": .tentative
        default: method == .cancel ? .cancelled : .confirmed
        }
        let location = component.first("LOCATION")?.text, notes = component.first("DESCRIPTION")?.text
        let named = ["X-GOOGLE-CONFERENCE", "X-MICROSOFT-SKYPETEAMSMEETINGURL", "CONFERENCE"].lazy
            .compactMap { component.first($0)?.value.trimmingCharacters(in: .whitespaces) }.first { $0.lowercased().hasPrefix("https://") }
        let conference = named ?? [location, notes, component.first("URL")?.value].lazy.compactMap { $0.flatMap(Self.meetingLink) }.first

        return RemoteEvent(
            id: .init(original.map { "\(uid)/\($0.key.basic)" } ?? uid), title: component.first("SUMMARY")?.text ?? "", location: location,
            notes: notes, time: time, recurrence: original == nil ? recurrence(component, of: time) : [],
            masterID: original.map { _ in .init(uid) }, originalStart: original?.key, status: status, organizer: organizer,
            attendees: attendees, conferenceURL: conference,
            isTransparent: component.first("TRANSP")?.value.trimmingCharacters(in: .whitespaces).uppercased() == "TRANSPARENT",
            updatedAt: component.first("DTSTAMP").flatMap { ICalDate.instant($0.value, zone: .gmt) }, iCalUID: uid,
            sequence: component.first("SEQUENCE").flatMap { Int($0.value.trimmingCharacters(in: .whitespaces)) } ?? 0)
    }

    private struct Moment {
        var key: OccurrenceKey
        var zone: String?
    }

    /// The values of a date property; of a period, only its start.
    private func moments(_ property: ICalProperty) -> [Moment] {
        property.value.split(separator: ",").compactMap { value in
            let text = (value.split(separator: "/").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
            if !text.uppercased().contains("T") { return CalendarDay(iso: text).map { Moment(key: .day($0)) } }
            if text.uppercased().hasSuffix("Z") { return ICalDate.instant(text, zone: .gmt).map { Moment(key: .instant($0), zone: "UTC") } }
            let (zone, name) = zones.zone(property.parameters["TZID"], at: text)
            return ICalDate.instant(text, zone: zone).map { Moment(key: .instant($0), zone: name) }
        }
    }

    private func time(from start: Moment, _ component: ICalComponent) -> EventTime {
        let end = component.first("DTEND").flatMap { moments($0).first }?.key
        let duration = component.first("DURATION").flatMap { Self.duration($0.value) }
        switch start.key {
        case let .day(day):
            let next = day.adding(days: 1)
            if case let .day(last)? = end { return .allDay(start: day, end: max(last, next)) }
            return .allDay(start: day, end: duration.map { max(next, day.adding(days: Int($0 / 86_400))) } ?? next)
        case let .instant(date):
            if case let .instant(last)? = end { return .timed(start: date, end: max(date, last), timeZone: start.zone) }
            return .timed(start: date, end: date.addingTimeInterval(max(0, duration ?? 0)), timeZone: start.zone)
        }
    }

    /// The dates are written anew: the rest of the app does not know the sender's zone names.
    private func recurrence(_ component: ICalComponent, of time: EventTime) -> [String] {
        let rules = component.all("RRULE").map { "RRULE:" + $0.value.trimmingCharacters(in: .whitespaces) }
        let dates = ["EXDATE", "RDATE"].compactMap { name in
            RecurrenceEditing.dates(name, component.all(name).flatMap(moments).compactMap { moment -> OccurrenceKey? in
                switch moment.key {
                case .day: time.isAllDay ? moment.key : nil
                case let .instant(date): time.isAllDay ? .day(CalendarDay(date, in: moment.zone.flatMap(TimeZone.init(identifier:)) ?? .gmt)) : moment.key
                }
            })
        }
        return rules + dates
    }

    private mutating func attendee(_ property: ICalProperty, organizer: EmailAddress?) -> EventAttendee? {
        guard let email = property.address else { return nil }
        if property.parameters["RSVP"]?.uppercased() == "TRUE" { repliesRequested.insert(email.lowercased()) }
        let response: AttendeeResponse = switch property.parameters["PARTSTAT"]?.uppercased() {
        case "ACCEPTED": .accepted
        case "TENTATIVE": .tentative
        case "DECLINED": .declined
        default: .needsAction
        }
        let role = property.parameters["ROLE"]?.uppercased(), type = property.parameters["CUTYPE"]?.uppercased()
        // Without a name some senders repeat the address.
        let name = property.personName.flatMap { $0.lowercased() == email.lowercased() ? nil : $0 }
        return EventAttendee(email: email, name: name, response: response, isOrganizer: email.lowercased() == organizer?.email.lowercased(),
                             isOptional: role == "OPT-PARTICIPANT" || role == "NON-PARTICIPANT", isResource: type == "ROOM" || type == "RESOURCE",
                             comment: property.parameters["X-RESPONSE-COMMENT"])
    }

    /// `PT1H30M`, `P1D`, `P2W`, in seconds.
    private static func duration(_ text: String) -> TimeInterval? {
        var text = Substring(text.trimmingCharacters(in: .whitespaces).uppercased())
        let isNegative = text.hasPrefix("-")
        text = text.drop { $0 == "+" || $0 == "-" }
        guard text.first == "P" else { return nil }
        let units: [Character: Double] = ["W": 604_800, "D": 86_400, "H": 3600, "M": 60, "S": 1]
        var total = 0.0, digits = ""
        for character in text.dropFirst() where character != "T" {
            if character.isASCII, character.isNumber { digits.append(character); continue }
            guard let unit = units[character], let value = Double(digits) else { return nil }
            total += value * unit
            digits = ""
        }
        // Longer than a century is junk, and the arithmetic on dates should not see it.
        guard total < 3_200_000_000 else { return nil }
        return isNegative ? -total : total
    }

    /// The first link to a video call in a text.
    private static func meetingLink(_ text: String) -> String? {
        var rest = Substring(text)
        while let range = rest.range(of: "https://", options: .caseInsensitive) {
            let link = rest[range.lowerBound...].prefix { !$0.isWhitespace && !"<>\"'()[]".contains($0) }
            rest = rest[link.endIndex...]
            let trimmed = String(link).trimmingCharacters(in: CharacterSet(charactersIn: ".,;"))
            guard let url = URLComponents(string: trimmed), let host = url.host?.lowercased() else { continue }
            func isAt(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
            let isMeeting = host == "meet.google.com" && url.path.count > 1
                || isAt("zoom.us") && ["/j/", "/my/", "/w/", "/s/"].contains { url.path.hasPrefix($0) }
                || host == "teams.microsoft.com" && (url.path.hasPrefix("/l/meetup-join") || url.path.hasPrefix("/meet/"))
                || host == "teams.live.com" && url.path.hasPrefix("/meet/")
                || isAt("webex.com") && url.path.count > 1
            if isMeeting { return trimmed }
        }
        return nil
    }
}
