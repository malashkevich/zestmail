import Foundation

// Changing the recurrence lines of a series: ending it, continuing it from an occurrence, moving it.

extension CalendarDay {
    func days(until other: CalendarDay) -> Int {
        CalendarDay.calendar(.gmt).dateComponents([.day], from: start(in: .gmt), to: other.start(in: .gmt)).day ?? 0
    }

    /// `20261223`.
    var basic: String { iso.filter { $0 != "-" } }
}

extension EventTime {
    /// The zone recurrence is computed in. All-day events use UTC midnights, as in `Recurrence`.
    var recurrenceZone: TimeZone {
        switch self {
        case .allDay: .gmt
        case let .timed(_, _, name): name.flatMap(TimeZone.init(identifier:)) ?? .current
        }
    }

    var startDay: CalendarDay { key.day(in: recurrenceZone) }

    /// The same length, starting at another occurrence of the series.
    func moved(to key: OccurrenceKey) -> EventTime {
        switch (self, key) {
        case let (.allDay(start, end), .day(day)): .allDay(start: day, end: day.adding(days: max(1, start.days(until: end))))
        case let (.timed(start, end, zone), .instant(date)):
            .timed(start: date, end: date.addingTimeInterval(end.timeIntervalSince(start)), timeZone: zone)
        // Only for data that contradicts itself: a series of days with an occurrence at an hour.
        case let (_, .day(day)): .allDay(start: day, end: day.adding(days: 1))
        case let (_, .instant(date)): .timed(start: date, end: date, timeZone: nil)
        }
    }
}

extension OccurrenceKey {
    func day(in zone: TimeZone) -> CalendarDay {
        switch self {
        case let .day(day): day
        case let .instant(date): CalendarDay(date, in: zone)
        }
    }

    /// The form `Recurrence.starts` works with.
    var date: Date {
        switch self {
        case let .day(day): day.start(in: .gmt)
        case let .instant(date): date
        }
    }

    /// `20261223T090000Z` or `20261223`.
    var basic: String {
        switch self {
        case let .day(day): return day.basic
        case let .instant(date):
            let time = CalendarDay.calendar(.gmt).dateComponents([.hour, .minute, .second], from: date)
            let value = String((time.hour ?? 0) * 10000 + (time.minute ?? 0) * 100 + (time.second ?? 0))
            return CalendarDay(date, in: .gmt).basic + "T" + String(repeating: "0", count: 6 - value.count) + value + "Z"
        }
    }
}

/// Moves a series as a whole: every occurrence by the same number of days and to the same time of day.
struct SeriesShift {
    private let days: Int
    private let time: EventTime
    private let seriesZone: TimeZone

    /// - Parameters:
    ///   - current: the time of the occurrence the user moved.
    ///   - new: where they moved it.
    init(series: EventTime, from current: EventTime, to new: EventTime) {
        // Each day in its own zone: changing only the zone keeps the date on the clock.
        days = current.startDay.days(until: new.startDay)
        time = new
        seriesZone = series.recurrenceZone
    }

    var changesDay: Bool { days != 0 }

    func time(at key: OccurrenceKey) -> EventTime {
        let day = key.day(in: seriesZone).adding(days: days)
        switch time {
        case .allDay: return time.moved(to: .day(day))
        case let .timed(start, _, _):
            let calendar = CalendarDay.calendar(time.recurrenceZone)
            var parts = calendar.dateComponents([.hour, .minute, .second], from: start)
            parts.year = day.year; parts.month = day.month; parts.day = day.day
            return time.moved(to: .instant(calendar.date(from: parts) ?? start))
        }
    }

    func rotate(_ weekday: Int) -> Int { ((weekday - 1 + days) % 7 + 7) % 7 + 1 }
}

enum RecurrenceEditing {
    private static let weekdayNames = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    private struct Line {
        var name: String
        var head: String
        var value: String

        init?(_ text: String) {
            guard let colon = text.firstIndex(of: ":") else { return nil }
            head = String(text[..<colon])
            value = String(text[text.index(after: colon)...])
            name = head.split(separator: ";").first.map { $0.uppercased() } ?? ""
        }

        var text: String { "\(head):\(value)" }

        /// The dates of an EXDATE or RDATE line, in the form the series names its occurrences.
        func keys(of series: EventTime) -> [OccurrenceKey] {
            let named = head.split(separator: ";").first { $0.uppercased().hasPrefix("TZID=") }.map { String($0.dropFirst(5)) }
            let zone = named.flatMap(TimeZone.init(identifier:)) ?? series.recurrenceZone
            return value.split(separator: ",").compactMap { ICalDate.instant(String($0), zone: zone) }.map {
                series.isAllDay ? .day(CalendarDay($0, in: .gmt)) : .instant($0)
            }
        }
    }

    /// Changes parts of a rule and keeps the others as they were written. nil removes a part.
    private static func rewrite(_ rule: String, _ changes: [String: String?]) -> String {
        var left = changes
        var parts = rule.split(separator: ";").compactMap { part -> String? in
            let name = part.prefix { $0 != "=" }.uppercased()
            guard let change = left.removeValue(forKey: name) else { return String(part) }
            return change.map { "\(name)=\($0)" }
        }
        for (name, value) in left.sorted(by: { $0.key < $1.key }) { if let value { parts.append("\(name)=\(value)") } }
        return parts.joined(separator: ";")
    }

    /// An EXDATE or RDATE line; nil if there is nothing in it.
    static func dates(_ name: String, _ keys: [OccurrenceKey]) -> String? {
        guard let first = keys.first else { return nil }
        let head = if case .day = first { "\(name);VALUE=DATE" } else { name }
        return "\(head):" + keys.map(\.basic).joined(separator: ",")
    }

    static func contains(_ key: OccurrenceKey, time: EventTime, lines: [String]) -> Bool {
        let isDay = if case .day = key { true } else { false }
        return isDay == time.isAllDay && !starts(time, lines, from: key.date, to: key.date.addingTimeInterval(0.001)).isEmpty
    }

    private static func starts(_ time: EventTime, _ lines: [String], from: Date, to: Date) -> [Date] {
        Recurrence.starts(first: time.key.date, lines: lines, zone: time.recurrenceZone, from: from, to: to)
    }

    /// The series up to `key`, which is no longer in it.
    static func ended(_ lines: [String], series: EventTime, before key: OccurrenceKey) -> [String] {
        // UNTIL is inclusive and has to be of the same kind as the start of the series.
        let last: OccurrenceKey = switch key {
        case let .day(day): .day(day.adding(days: -1))
        case let .instant(date): .instant(date.addingTimeInterval(-1))
        }
        return lines.compactMap { text in
            guard var line = Line(text) else { return text }
            switch line.name {
            case "RRULE":
                line.value = rewrite(line.value, ["COUNT": String?.none, "UNTIL": last.basic])
                return line.text
            case "EXDATE", "RDATE": return dates(line.name, line.keys(of: series).filter { $0.date < key.date })
            default: return text
            }
        }
    }

    /// The rest of the series, for a new one that starts at `key`.
    static func continued(_ lines: [String], series: EventTime, from key: OccurrenceKey) -> [String] {
        lines.compactMap { text in
            guard var line = Line(text) else { return text }
            switch line.name {
            case "RRULE":
                if let count = RecurrenceRule(parsing: line.value)?.count {
                    let passed = starts(series, [text], from: series.key.date, to: key.date).count
                    line.value = rewrite(line.value, ["COUNT": String(max(1, count - passed))])
                }
                return line.text
            case "EXDATE", "RDATE": return dates(line.name, line.keys(of: series).filter { $0.date >= key.date })
            default: return text
            }
        }
    }

    static func shifted(_ lines: [String], series: EventTime, by shift: SeriesShift) throws -> [String] {
        try lines.compactMap { text in
            guard var line = Line(text) else { return text }
            switch line.name {
            case "RRULE":
                guard let rule = RecurrenceRule(parsing: line.value) else {
                    if shift.changesDay { throw CalendarEditError.seriesDayIsFixed }
                    return text
                }
                var changes: [String: String?] = [:]
                if shift.changesDay {
                    let hasFixedDay = !rule.byMonthDay.isEmpty || !rule.byMonth.isEmpty || !rule.bySetPosition.isEmpty
                    switch rule.frequency {
                    case .daily, .weekly:
                        if hasFixedDay { throw CalendarEditError.seriesDayIsFixed }
                        if !rule.byDay.isEmpty {
                            changes["BYDAY"] = rule.byDay.map { weekdayNames[shift.rotate($0.weekday) - 1] }.joined(separator: ",")
                        }
                    case .monthly, .yearly:
                        if hasFixedDay || !rule.byDay.isEmpty { throw CalendarEditError.seriesDayIsFixed }
                    }
                }
                if let until = rule.until {
                    // The end is moved with the last occurrence, or a later time of day would cut that one off.
                    let end = switch until {
                    case let .day(day): day.adding(days: 1).start(in: series.recurrenceZone)
                    case let .instant(date): date.addingTimeInterval(1)
                    }
                    let last = starts(series, [text], from: series.key.date, to: end).last ?? series.key.date
                    let key: OccurrenceKey = series.isAllDay ? .day(CalendarDay(last, in: .gmt)) : .instant(last)
                    changes["UNTIL"] = shift.time(at: key).key.basic
                }
                line.value = rewrite(line.value, changes)
                return line.text
            case "EXDATE", "RDATE": return dates(line.name, line.keys(of: series).map { shift.time(at: $0).key })
            default: return text
            }
        }
    }
}
