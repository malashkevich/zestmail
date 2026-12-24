import Foundation

/// One `RRULE` of iCalendar (RFC 5545). Covers what calendars actually produce: daily, weekly, monthly and yearly
/// rules with INTERVAL, COUNT, UNTIL, BYDAY, BYMONTHDAY, BYMONTH, BYSETPOS and WKST. Rules by hour, week number or
/// day of the year are not supported: `init` returns nil for them and the series shows only its first event.
public struct RecurrenceRule: Hashable, Sendable {
    public enum Frequency: String, Sendable { case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY" }

    public struct Weekday: Hashable, Sendable {
        /// `2` in "the second Monday", `-1` in "the last Friday"; nil means every such day.
        public var ordinal: Int?
        /// 1 is Sunday … 7 is Saturday, as in `Calendar`.
        public var weekday: Int
        public init(ordinal: Int? = nil, weekday: Int) { self.ordinal = ordinal; self.weekday = weekday }
    }

    public enum Until: Hashable, Sendable {
        /// The whole of this day still counts.
        case day(CalendarDay)
        case instant(Date)
    }

    public var frequency: Frequency
    public var interval = 1
    public var count: Int?
    public var until: Until?
    public var byDay: [Weekday] = []
    public var byMonthDay: [Int] = []
    public var byMonth: [Int] = []
    public var bySetPosition: [Int] = []
    /// The first day of the week, for rules that repeat every few weeks. Monday unless WKST says otherwise.
    public var weekStart = 2

    public init(frequency: Frequency) { self.frequency = frequency }

    private static let weekdays = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]
    private static let unsupported: Set<String> = ["BYHOUR", "BYMINUTE", "BYSECOND", "BYWEEKNO", "BYYEARDAY"]

    /// - Parameter line: `RRULE:FREQ=WEEKLY;BYDAY=MO,WE` or just the part after the colon.
    public init?(parsing line: String) {
        var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = text.firstIndex(of: ":"), text[..<colon].uppercased() == "RRULE" { text = String(text[text.index(after: colon)...]) }
        var fields: [String: String] = [:]
        for part in text.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            fields[pair[0].uppercased()] = String(pair[1]).uppercased()
        }
        guard let frequency = fields["FREQ"].flatMap(Frequency.init), Self.unsupported.isDisjoint(with: fields.keys) else { return nil }
        self.frequency = frequency
        if let value = fields["INTERVAL"].flatMap({ Int($0) }), value > 0 { interval = min(value, 10_000) }
        if let value = fields["COUNT"].flatMap({ Int($0) }), value > 0 { count = value }
        if let value = fields["UNTIL"] {
            if value.contains("T"), let date = ICalDate.instant(value, zone: .gmt) { until = .instant(date) }
            else if let day = CalendarDay(iso: value) { until = .day(day) }
        }
        if let value = fields["WKST"], let day = Self.weekdays[value] { weekStart = day }
        for item in fields["BYDAY"]?.split(separator: ",") ?? [] {
            guard item.count >= 2, let weekday = Self.weekdays[String(item.suffix(2))] else { return nil }
            let prefix = item.dropLast(2)
            if prefix.isEmpty { byDay.append(Weekday(weekday: weekday)) }
            else if let ordinal = Int(prefix), ordinal != 0 { byDay.append(Weekday(ordinal: ordinal, weekday: weekday)) }
            else { return nil }
        }
        let numbers = { (key: String) in (fields[key]?.split(separator: ",") ?? []).compactMap { Int($0) }.filter { $0 != 0 } }
        byMonthDay = numbers("BYMONTHDAY")
        byMonth = numbers("BYMONTH").filter { (1...12).contains($0) }
        bySetPosition = numbers("BYSETPOS")
    }
}

/// Date values of iCalendar.
enum ICalDate {
    /// `20261223T100000Z` is UTC, `20261223T100000` is local to `zone`, `20261223` is midnight in `zone`.
    static func instant(_ text: String, zone: TimeZone) -> Date? {
        let text = text.trimmingCharacters(in: .whitespaces).uppercased()
        let isUTC = text.hasSuffix("Z")
        let parts = (isUTC ? String(text.dropLast()) : text).split(separator: "T", maxSplits: 1)
        guard let datePart = parts.first, let day = CalendarDay(iso: String(datePart)) else { return nil }
        var components = DateComponents(year: day.year, month: day.month, day: day.day)
        if parts.count == 2 {
            guard parts[1].count == 6, let value = Int(parts[1]) else { return nil }
            components.hour = value / 10000; components.minute = value / 100 % 100; components.second = value % 100
        }
        return CalendarDay.calendar(isUTC ? .gmt : zone).date(from: components)
    }
}

/// Turns a series into its occurrences. The rule is applied in the event's own time zone, so "every day at 10:00"
/// stays at 10:00 across a clock change.
public enum Recurrence {
    /// A safety limit on the periods one rule may walk through.
    private static let maxPeriods = 20_000

    /// The occurrences of an event that overlap `window`, in order. An event without rules gives itself, if it
    /// overlaps. Exceptions are not known here: the caller removes the occurrences they replace.
    ///
    /// - Parameter displayZone: the zone of the person looking: all-day events run from their midnight. Also the
    ///   zone of a timed event that does not name one.
    public static func occurrences(of time: EventTime, lines: [String], overlapping window: DateInterval,
                                   displayZone: TimeZone) -> [EventTime] {
        let found: [EventTime]
        switch time {
        case let .timed(start, end, zoneName):
            let length = max(0, end.timeIntervalSince(start))
            let zone = zoneName.flatMap(TimeZone.init(identifier:)) ?? displayZone
            found = starts(first: start, lines: lines, zone: zone, from: window.start.addingTimeInterval(-length), to: window.end)
                .map { .timed(start: $0, end: $0.addingTimeInterval(length), timeZone: zoneName) }
        case let .allDay(start, end):
            // Days are computed as UTC midnights: no clock changes, and the result does not depend on the viewer.
            let zone = TimeZone.gmt
            let first = start.start(in: zone)
            let length = max(1, CalendarDay.calendar(zone).dateComponents([.day], from: first, to: end.start(in: zone)).day ?? 1)
            let from = CalendarDay(window.start, in: displayZone).adding(days: -length).start(in: zone)
            let to = CalendarDay(window.end, in: displayZone).adding(days: 1).start(in: zone)
            found = starts(first: first, lines: lines, zone: zone, from: from, to: to).map {
                let day = CalendarDay($0, in: zone)
                return .allDay(start: day, end: day.adding(days: length))
            }
        }
        return found.filter {
            let span = $0.interval(in: displayZone)
            // An event of zero length sits at its start.
            return span.start < window.end && (span.end > window.start || span.start >= window.start)
        }
    }

    /// The starts of a series that fall in `from ..< to`, in order.
    ///
    /// - Parameters:
    ///   - first: the start of the first event (DTSTART). It is an occurrence whatever the rules say.
    ///   - lines: `RRULE`, `EXDATE` and `RDATE` lines. Unknown lines and unsupported rules are skipped.
    public static func starts(first: Date, lines: [String], zone: TimeZone, from: Date, to: Date) -> [Date] {
        var rules: [RecurrenceRule] = []
        var excluded: Set<Date> = []
        var result: Set<Date> = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let head = line[..<colon].split(separator: ";").map(String.init)
            let value = String(line[line.index(after: colon)...])
            switch head.first?.uppercased() {
            case "RRULE":
                if let rule = RecurrenceRule(parsing: value) { rules.append(rule) }
            case "EXDATE", "RDATE":
                let named = head.dropFirst().first { $0.uppercased().hasPrefix("TZID=") }.map { String($0.dropFirst(5)) }
                let valueZone = named.flatMap(TimeZone.init(identifier:)) ?? zone
                let dates = value.split(separator: ",").compactMap { ICalDate.instant(String($0), zone: valueZone) }
                if head.first?.uppercased() == "EXDATE" { excluded.formUnion(dates) }
                else { result.formUnion(dates.filter { $0 >= from && $0 < to }) }
            default:
                continue
            }
        }
        if first >= from, first < to { result.insert(first) }
        for rule in rules { result.formUnion(expand(rule, first: first, zone: zone, from: from, to: to)) }
        return result.subtracting(excluded).sorted()
    }

    private static func expand(_ rule: RecurrenceRule, first: Date, zone: TimeZone, from: Date, to: Date) -> [Date] {
        let calendar = CalendarDay.calendar(zone)
        let start = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: first)
        guard let year = start.year, let month = start.month, let day = start.day, let weekday = start.weekday else { return [] }
        let dayStart = calendar.startOfDay(for: first)

        func date(_ year: Int, _ month: Int, _ day: Int) -> Date? {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: start.hour, minute: start.minute, second: start.second))
        }
        func daysInMonth(_ year: Int, _ month: Int) -> Int {
            calendar.date(from: DateComponents(year: year, month: month, day: 1))
                .flatMap { calendar.range(of: .day, in: .month, for: $0)?.count } ?? 0
        }
        func weekdayOf(_ year: Int, _ month: Int, _ day: Int) -> Int {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)).map { calendar.component(.weekday, from: $0) } ?? 0
        }
        func matchesMonthDay(_ day: Int, of length: Int) -> Bool {
            rule.byMonthDay.isEmpty || rule.byMonthDay.contains { $0 > 0 ? $0 == day : length + $0 + 1 == day }
        }
        /// The days of one month the rule picks.
        func days(_ year: Int, _ month: Int) -> [Int] {
            let length = daysInMonth(year, month)
            guard length > 0 else { return [] }
            var picked: Set<Int> = []
            if !rule.byDay.isEmpty {
                for item in rule.byDay {
                    let all = (1...length).filter { weekdayOf(year, month, $0) == item.weekday }
                    guard let ordinal = item.ordinal else { picked.formUnion(all); continue }
                    let index = ordinal > 0 ? ordinal - 1 : all.count + ordinal
                    if all.indices.contains(index) { picked.insert(all[index]) }
                }
                picked = picked.filter { matchesMonthDay($0, of: length) }
            } else if !rule.byMonthDay.isEmpty {
                picked = Set((1...length).filter { matchesMonthDay($0, of: length) })
            } else if day <= length {
                picked = [day]
            }
            return picked.sorted()
        }
        func positions(_ dates: [Date]) -> [Date] {
            guard !rule.bySetPosition.isEmpty else { return dates }
            return rule.bySetPosition.compactMap { position -> Date? in
                let index = position > 0 ? position - 1 : dates.count + position
                return dates.indices.contains(index) ? dates[index] : nil
            }.sorted()
        }

        /// Where period `index` begins, and the occurrences in it.
        func period(_ index: Int) -> (start: Date, dates: [Date])? {
            let step = index * rule.interval
            switch rule.frequency {
            case .daily:
                guard let begin = calendar.date(byAdding: .day, value: step, to: dayStart) else { return nil }
                let parts = calendar.dateComponents([.year, .month, .day, .weekday], from: begin)
                guard let y = parts.year, let m = parts.month, let d = parts.day, let w = parts.weekday else { return nil }
                let fits = (rule.byMonth.isEmpty || rule.byMonth.contains(m))
                    && (rule.byDay.isEmpty || rule.byDay.contains { $0.weekday == w })
                    && matchesMonthDay(d, of: daysInMonth(y, m))
                return (begin, fits ? [date(y, m, d)].compactMap { $0 } : [])
            case .weekly:
                let back = (weekday - rule.weekStart + 7) % 7
                guard let begin = calendar.date(byAdding: .day, value: step * 7 - back, to: dayStart) else { return nil }
                let wanted = rule.byDay.isEmpty ? [weekday] : rule.byDay.map(\.weekday)
                let dates = (0..<7).compactMap { offset -> Date? in
                    guard let current = calendar.date(byAdding: .day, value: offset, to: begin) else { return nil }
                    let parts = calendar.dateComponents([.year, .month, .day, .weekday], from: current)
                    guard let y = parts.year, let m = parts.month, let d = parts.day, let w = parts.weekday,
                          wanted.contains(w), rule.byMonth.isEmpty || rule.byMonth.contains(m) else { return nil }
                    return date(y, m, d)
                }
                return (begin, dates)
            case .monthly:
                guard let begin = calendar.date(from: DateComponents(year: year, month: month + step, day: 1)) else { return nil }
                let parts = calendar.dateComponents([.year, .month], from: begin)
                guard let y = parts.year, let m = parts.month else { return nil }
                guard rule.byMonth.isEmpty || rule.byMonth.contains(m) else { return (begin, []) }
                return (begin, positions(days(y, m).compactMap { date(y, m, $0) }))
            case .yearly:
                let y = year + step
                guard let begin = calendar.date(from: DateComponents(year: y, month: 1, day: 1)) else { return nil }
                let months = rule.byMonth.isEmpty ? [month] : rule.byMonth.sorted()
                return (begin, positions(months.flatMap { m in days(y, m).compactMap { date(y, m, $0) } }))
            }
        }

        // Without COUNT the periods before the window can be skipped; with it every occurrence has to be counted.
        var index = 0
        if rule.count == nil, from > first {
            let passed: Int = switch rule.frequency {
            case .daily: calendar.dateComponents([.day], from: dayStart, to: from).day ?? 0
            case .weekly: (calendar.dateComponents([.day], from: dayStart, to: from).day ?? 0) / 7
            case .monthly: calendar.dateComponents([.month], from: dayStart, to: from).month ?? 0
            case .yearly: calendar.dateComponents([.year], from: dayStart, to: from).year ?? 0
            }
            index = max(0, passed / rule.interval - 1)
        }
        let limit: Date? = switch rule.until {
        case let .instant(date): date
        case let .day(day): day.adding(days: 1).start(in: zone).addingTimeInterval(-1)
        case nil: nil
        }

        var found: [Date] = []
        // The first event is an occurrence and counts.
        var emitted = 1
        for _ in 0..<maxPeriods {
            guard let current = period(index), current.start < to else { break }
            if let limit, current.start > limit { break }
            index += 1
            for date in current.dates.sorted() where date > first {
                if let limit, date > limit { return found }
                if let count = rule.count, emitted >= count { return found }
                emitted += 1
                if date >= to { return found }
                if date >= from { found.append(date) }
            }
        }
        return found
    }
}
