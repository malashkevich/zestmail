import Foundation

// Quick add: one typed line becomes an event. English and Russian are both understood at all times, whatever the
// system language, and may be mixed.
//
// The line is cut into words, numbers and symbols. A single pass from left to right tries every kind of phrase at each
// token; what is recognized is marked, and the unmarked rest is the title. Only then are the parts put together,
// because they depend on each other: the day meant by "Friday" depends on the hour, "at 7" on the word "morning".

public struct QuickAddResult: Hashable, Sendable {
    /// The text without the recognized phrases. Empty if there was nothing else.
    public var title: String
    public var time: EventTime
    public var location: String?
    /// `RRULE:…` lines, empty if the event does not repeat.
    public var recurrence: [String]
    /// The phrases of the input that were understood, prepositions included, in order and without overlaps.
    public var recognized: [Range<String.Index>]
    /// The text names a day. A repeat alone ("every Monday") does not count.
    public var hasExplicitDate: Bool
    /// The text names an hour or a part of the day.
    public var hasExplicitTime: Bool

    public init(title: String, time: EventTime, location: String? = nil, recurrence: [String] = [],
                recognized: [Range<String.Index>] = [], hasExplicitDate: Bool = false, hasExplicitTime: Bool = false) {
        self.title = title; self.time = time; self.location = location; self.recurrence = recurrence
        self.recognized = recognized; self.hasExplicitDate = hasExplicitDate; self.hasExplicitTime = hasExplicitTime
    }
}

public enum QuickAdd {
    /// Reads one line of text as an event. nil if the text is blank.
    ///
    /// Days:
    /// - A bare weekday is the next such day after today. If today is that weekday, it means today when an hour is
    ///   given and is still ahead, otherwise a week from now. "This Friday" may be today.
    /// - "Next Friday" is the Friday of the next calendar week, which starts on `calendar.firstWeekday`.
    /// - A date without a year is the nearest one that is not over yet. Numbers are read as day.month.
    /// - No date: an hour means today, or tomorrow if it has passed. A weekday repeat starts on the next matching day.
    /// - The first date, time and repeat win; later ones stay in the title. "Weekly" still takes days from a later repeat.
    ///
    /// Hours:
    /// - Without am, pm or a part of the day, 1–7 are in the afternoon and evening, 8–11 in the morning, 12 is noon;
    ///   the same with minutes ("7:30"). A leading zero ("07:30") or an hour above 12 is taken literally.
    /// - "Morning", "afternoon" or "evening" anywhere in the text settles such an hour. Without an hour they mean 9:00,
    ///   13:00 and 19:00, night means 22:00; an English one that reads as part of the title ("Morning run") does not.
    /// - Midnight is the start of the named day, but for today it is the coming one.
    /// - The end of a range is the first matching hour after its start, if need be on the next day.
    ///
    /// What is missing:
    /// - A date or a repeat without an hour makes an all-day event. With a duration in hours or minutes it starts at 9:00,
    ///   or for today at the next full hour.
    /// - Neither a date nor an hour: the next full hour.
    ///
    /// - Parameters:
    ///   - calendar: gives the time zone and the first day of the week; days are always Gregorian.
    ///   - defaultDuration: the length of an event with a start and no end.
    public static func parse(_ text: String, now: Date, calendar: Calendar, defaultDuration: TimeInterval) -> QuickAddResult? {
        guard text.contains(where: { !$0.isWhitespace }) else { return nil }
        var parser = QuickAddParser(text: text, now: now, zone: calendar.timeZone, firstWeekday: calendar.firstWeekday)
        parser.scan()
        return parser.result(defaultDuration: max(0, defaultDuration))
    }
}

// MARK: - Tokens

private struct Token {
    enum Kind { case word, number, symbol }

    var kind: Kind
    var range: Range<String.Index>
    /// Lowercase, with "ё" as "е" and a straight apostrophe.
    var text: String
    /// Written together with the previous token.
    var isGlued: Bool
    var isCapitalized: Bool

    static func split(_ source: String) -> [Token] {
        var tokens: [Token] = []
        var index = source.startIndex
        var isGlued = false
        while index < source.endIndex {
            let first = source[index]
            var end = source.index(after: index)
            if first.isWhitespace { isGlued = false; index = end; continue }
            let kind: Kind = isDigit(first) ? .number : first.isLetter ? .word : .symbol
            while kind != .symbol, end < source.endIndex {
                let next = source[end]
                if kind == .number ? isDigit(next) : next.isLetter { end = source.index(after: end); continue }
                // An apostrophe between letters belongs to the word: "o'clock", "Anna's".
                let after = source.index(after: end)
                guard kind == .word, isApostrophe(next), after < source.endIndex, source[after].isLetter else { break }
                end = after
            }
            let folded = String(source[index..<end].lowercased().map { $0 == "ё" ? "е" : isApostrophe($0) ? "'" : $0 })
            tokens.append(Token(kind: kind, range: index..<end, text: folded, isGlued: isGlued, isCapitalized: first.isUppercase))
            isGlued = true
            index = end
        }
        return tokens
    }

    private static func isDigit(_ character: Character) -> Bool { character.isASCII && character.isNumber }
    private static func isApostrophe(_ character: Character) -> Bool { character == "'" || character == "’" }
}

// MARK: - Vocabulary

private enum Daypart {
    case morning, afternoon, evening, night

    /// Used when no hour is given.
    var defaultHour: Int {
        switch self { case .morning: 9; case .afternoon: 13; case .evening: 19; case .night: 22 }
    }

    /// The hour of the day for an hour of the 12-hour clock.
    func hour(_ hour: Int) -> Int {
        switch (self, hour) {
        case (.afternoon, 1...7), (.evening, 4...11), (.night, 6...11): hour + 12
        case (.morning, 12), (.evening, 12), (.night, 12): 0
        default: hour
        }
    }
}

private enum Unit { case minute, hour, day, week, month, year }

/// Weekdays are numbered as in `Calendar`: 1 is Sunday.
private enum Words {
    static let weekdays = table([
        1: "sunday sun воскресенье воскресенья воскресенью вс",
        2: "monday mon понедельник понедельника понедельнику пн",
        3: "tuesday tue tues вторник вторника вторнику вт",
        4: "wednesday wed среда среду среды среде ср",
        5: "thursday thu thur thurs четверг четверга четвергу чт",
        6: "friday fri пятница пятницу пятницы пятнице пт",
        7: "saturday sat суббота субботу субботы субботе сб",
    ])
    /// Forms that mean every such day by themselves.
    static let pluralWeekdays = table([
        1: "sundays воскресеньям", 2: "mondays понедельникам", 3: "tuesdays вторникам", 4: "wednesdays средам",
        5: "thursdays четвергам", 6: "fridays пятницам", 7: "saturdays субботам",
    ])
    /// «по понедельникам», «по пн»
    static let weekdaysAfterPo = pluralWeekdays.merging(weekdays.filter { $0.key.count == 2 }) { first, _ in first }
    /// Abbreviations that are also ordinary words: they need something around them that suggests a date.
    static let doubtfulWeekdays: Set = ["sat", "sun", "wed"]
    static let months = table([
        1: "january jan январь января январе янв", 2: "february feb февраль февраля феврале фев февр",
        3: "march mar март марта марте мар", 4: "april apr апрель апреля апреле апр", 5: "may май мая мае",
        6: "june jun июнь июня июне июн", 7: "july jul июль июля июле июл", 8: "august aug август августа августе авг",
        9: "september sep sept сентябрь сентября сентябре сен сент", 10: "october oct октябрь октября октябре окт",
        11: "november nov ноябрь ноября ноябре ноя нояб", 12: "december dec декабрь декабря декабре дек",
    ])
    static let units: [String: Unit] = table([
        .minute: "m min mins minute minutes мин минута минуту минуты минут", .hour: "h hr hrs hour hours ч час часа часов",
        .day: "day days день дня дней", .week: "week weeks неделя неделю недели недель",
        .month: "month months месяц месяца месяцев", .year: "year years год года лет",
    ])
    static let englishDayparts: [String: Daypart] = [
        "morning": .morning, "afternoon": .afternoon, "evening": .evening, "night": .night,
    ]
    /// «утром»
    static let russianDayparts: [String: Daypart] = ["утром": .morning, "днем": .afternoon, "вечером": .evening, "ночью": .night]
    /// «7 утра»
    static let hourDayparts: [String: Daypart] = ["утра": .morning, "дня": .afternoon, "вечера": .evening, "ночи": .night]
    /// «каждое утро»
    static let repeatedDayparts = englishDayparts.merging(["утро": .morning, "вечер": .evening, "ночь": .night]) { first, _ in first }

    static let dashes: Set = ["-", "–", "—"]
    static let untilDay = dashes.union(["to", "till", "until", "through", "по", "до"])
    static let at: Set = ["at", "@", "в", "во"]
    static let from: Set = ["from", "between", "с", "со"]
    static let starting: Set = ["starting", "начиная"]
    static let beforeClearTime: Set = ["by", "for", "on", "к", "на"]
    static let beforeDate: Set = ["on", "at", "by", "for", "from", "the", "starting", "в", "во", "на", "к", "с", "со", "начиная"]
    /// After these a date or an hour is a limit or lies in the past, so it is not when the event happens.
    static let blocking: Set = ["until", "till", "before", "after", "since", "last", "до", "после", "прошлый", "прошлую", "прошлое"]
    static let next: Set = ["next", "следующий", "следующую", "следующее", "следующего", "следующей"]
    static let this: Set = ["this", "coming", "этот", "эту", "это", "ближайший", "ближайшую", "ближайшее"]
    static let every: Set = ["every", "each", "каждый", "каждую", "каждое", "каждые"]
    static let and: Set = ["and", "и", "&", ","]
    static let places: Set = ["at", "in", "в", "во", "на"]
    /// Dropped if they are left at the end of the title. "In" is not here: "Check in tomorrow".
    static let dangling: Set = ["at", "@", "on", "from", "в", "во", "на", "с", "со", "к"]

    private static func table<Value>(_ entries: [Value: String]) -> [String: Value] {
        var result: [String: Value] = [:]
        for (value, words) in entries {
            for word in words.split(separator: " ") { result[String(word)] = value }
        }
        return result
    }
}

// MARK: - What the phrases say

private enum DayReference {
    case day(CalendarDay)
    /// The next one, see `QuickAdd.parse`.
    case weekday(Int)
    /// The nearest one that is not over.
    case date(month: Int, day: Int)
}

private struct Clock {
    enum Style {
        /// 1–12 without a hint which half of the day it is.
        case ambiguous
        case literal
        /// Literal, but written with am, pm or a part of the day, which then covers the start of a range too: "2-3pm".
        case marked
    }

    var hour: Int
    var minute = 0
    var style: Style

    var minutes: Int { hour * 60 + minute }

    /// The first moment after `start` that this can mean, in minutes from the midnight before `start`.
    func minutes(after start: Int) -> Int {
        var value = style == .ambiguous ? hour % 12 * 60 + minute : minutes
        while value <= start { value += style == .ambiguous ? 12 * 60 : 24 * 60 }
        return value
    }
}

/// Minutes from midnight; the end can be past the next one.
private struct ClockSpan {
    var start: Clock
    var end: Clock?

    func resolved(hint: Daypart?) -> (start: Int, end: Int?) {
        let start = startMinutes(hint: hint)
        guard let end else { return (start, nil) }
        let finish = end.minutes(after: start)
        // "7 to 3" is a working day rather than a night.
        if self.start.style == .ambiguous, end.style == .ambiguous, hint == nil, self.start.hour < 8, finish >= 24 * 60 {
            return (self.start.minutes, end.minutes(after: self.start.minutes))
        }
        return (start, finish)
    }

    private func startMinutes(hint: Daypart?) -> Int {
        guard start.style == .ambiguous else { return start.minutes }
        if let hint { return hint.hour(start.hour) * 60 + start.minute }
        let morning = start.hour % 12 * 60 + start.minute, evening = morning + 12 * 60
        switch end?.style {
        case .marked:
            // The same half of the day as the end if that leaves the start before it: "2-3pm", but "11-1pm".
            let end = end!.minutes > morning ? end!.minutes : end!.minutes + 24 * 60
            return evening < end ? evening : morning
        case .literal where start.hour != 12:
            // The end is on the 24-hour clock, so the start most likely is too.
            return start.hour <= 5 && evening < end!.minutes ? evening : morning
        default:
            return start.hour <= 7 || start.hour == 12 ? evening : morning
        }
    }
}

private enum Amount {
    case seconds(Double)
    case days(Int)
    case months(Int)
}

// MARK: - Parser

private struct QuickAddParser {
    let text: String
    let tokens: [Token]
    let now: Date
    let zone: TimeZone
    let firstWeekday: Int
    let today: CalendarDay

    /// Tokens of recognized phrases.
    private var isUsed: [Bool]
    private var phrases: [Range<Int>] = []

    private var day: DayReference?
    private var lastDay: DayReference?
    /// "Tonight at 1" is after midnight.
    private var isTonight = false
    private var clock: ClockSpan?
    private var daypart: Daypart?
    /// "In 2 hours": a day and a time at once.
    private var instant: Date?
    private var duration: Amount?
    private var isAllDay = false
    private var rule: RecurrenceRule?

    init(text: String, now: Date, zone: TimeZone, firstWeekday: Int) {
        self.text = text; self.now = now; self.zone = zone; self.firstWeekday = firstWeekday
        tokens = Token.split(text)
        today = CalendarDay(now, in: zone)
        isUsed = Array(repeating: false, count: tokens.count)
    }

    /// Every `take` function recognizes one kind of phrase that starts at a token. It returns the index after the phrase,
    /// or nil, and then has changed nothing.
    mutating func scan() {
        var index = 0
        while index < tokens.count {
            guard startsPhrase(index), let end = take(at: index) else { index += 1; continue }
            for used in index..<end { isUsed[used] = true }
            phrases.append(index..<end)
            index = end
        }
    }

    private mutating func take(at index: Int) -> Int? {
        takeRepeat(index) ?? takeOffset(index) ?? takeDuration(index) ?? takeAllDay(index)
            ?? takeDate(index) ?? takeTime(index) ?? takeDaypart(index)
    }

    // MARK: Looking at tokens

    /// The token as a word or symbol; empty past either end, so that patterns need no bounds checks.
    private func word(_ index: Int) -> String {
        tokens.indices.contains(index) ? tokens[index].text : ""
    }

    private func number(_ index: Int, digits: ClosedRange<Int>) -> Int? {
        guard tokens.indices.contains(index), tokens[index].kind == .number, digits.contains(tokens[index].text.count) else { return nil }
        return Int(tokens[index].text)
    }

    private func isGlued(_ index: Int) -> Bool { tokens.indices.contains(index) && tokens[index].isGlued }

    private func isUsedBefore(_ index: Int) -> Bool {
        let previous = word(index - 1) == "," ? index - 2 : index - 1
        return previous >= 0 && isUsed[previous]
    }

    /// Keeps parts of names, links and compounds out: "zoom.us/today", "B2", "pre-monday".
    private func startsPhrase(_ index: Int) -> Bool {
        !isGlued(index) || [",", ";", "(", "[", "«", "“", "\"", "!", "?", "–", "—"].contains(word(index - 1))
    }

    /// `index` is the first token after the phrase.
    private func endsPhrase(_ index: Int) -> Bool {
        // Dots and the like end it only if nothing is written right after them: not in "today.com" or "13:30".
        var index = index
        while isGlued(index), [".", ":", "-", "…"].contains(word(index)) { index += 1 }
        guard isGlued(index) else { return true }
        switch word(index) {
        case ")", "]", "»", "”", "\"", "!", "?": return true
        case ",", ";", "–", "—": return !(isGlued(index + 1) && tokens[index + 1].kind == .number)
        default: return false
        }
    }

    private func isBlocked(_ index: Int) -> Bool { Words.blocking.contains(word(index - 1)) }

    private func meridiem(_ index: Int) -> (isPM: Bool, next: Int)? {
        switch word(index) {
        case "am": return (false, index + 1)
        case "pm": return (true, index + 1)
        case "a", "p":
            guard word(index + 1) == ".", isGlued(index + 1), word(index + 2) == "m", isGlued(index + 2) else { return nil }
            let hasDot = word(index + 3) == "." && isGlued(index + 3)
            return (word(index) == "p", index + (hasDot ? 4 : 3))
        default: return nil
        }
    }

    // MARK: Amounts

    /// "45 min", "1.5h", "an hour", "1 hour 30 minutes", «полчаса», «неделю».
    private func amount(_ index: Int) -> (value: Amount, next: Int)? {
        switch word(index) {
        case "полчаса": return (.seconds(1800), index + 1)
        case "полтора" where word(index + 1) == "часа": return (.seconds(5400), index + 2)
        case "half":
            let next = ["an", "a"].contains(word(index + 1)) ? index + 2 : index + 1
            return word(next) == "hour" ? (.seconds(1800), next + 1) : nil
        case "a", "an", "one": return quantity(1, unitAt: index + 1)
        default: break
        }
        if ["час", "минуту", "день", "неделю", "месяц", "год"].contains(word(index)) { return quantity(1, unitAt: index) }
        guard let whole = number(index, digits: 1...3) else { return nil }
        if [".", ","].contains(word(index + 1)), isGlued(index + 1), isGlued(index + 2), number(index + 2, digits: 1...2) != nil,
           let value = Double("\(whole).\(word(index + 2))") {
            return quantity(value, unitAt: index + 3)
        }
        guard let hours = quantity(Double(whole), unitAt: index + 1) else { return nil }
        if Words.units[word(index + 1)] == .hour, case let .seconds(seconds) = hours.value,
           let minutes = number(index + 2, digits: 1...2), Words.units[word(index + 3)] == .minute {
            return (.seconds(seconds + Double(minutes) * 60), index + 4)
        }
        return hours
    }

    private func quantity(_ value: Double, unitAt index: Int) -> (value: Amount, next: Int)? {
        guard value > 0, let unit = Words.units[word(index)] else { return nil }
        let next = index + 1
        switch unit {
        case .minute: return (.seconds(value * 60), next)
        case .hour: return (.seconds(value * 3600), next)
        default: break
        }
        guard let count = Int(exactly: value) else { return nil }
        switch unit {
        case .day: return (.days(count), next)
        case .week: return (.days(count * 7), next)
        case .month: return (.months(count), next)
        default: return (.months(count * 12), next)
        }
    }

    /// "in 3 days", «через неделю», "in 2 hours".
    private mutating func takeOffset(_ index: Int) -> Int? {
        guard day == nil, ["in", "через"].contains(word(index)), let (value, next) = amount(index + 1), endsPhrase(next) else { return nil }
        switch value {
        case let .seconds(seconds):
            guard clock == nil, daypart == nil else { return nil }
            instant = Date(timeIntervalSince1970: ((now.timeIntervalSince1970 + seconds) / 60).rounded(.down) * 60)
            day = .day(CalendarDay(instant!, in: zone))
        case let .days(count): day = .day(today.adding(days: count))
        case let .months(count):
            let moved = CalendarDay.calendar(.gmt).date(byAdding: .month, value: count, to: today.start(in: .gmt))
            day = .day(moved.map { CalendarDay($0, in: .gmt) } ?? today)
        }
        return next
    }

    /// "for 45 min", «на полчаса», "for 3 days".
    private mutating func takeDuration(_ index: Int) -> Int? {
        guard duration == nil, ["for", "на"].contains(word(index)), let (value, next) = amount(index + 1), endsPhrase(next),
              // «на 3 часа дня» is an hour, not a length.
              Words.hourDayparts[word(next)] == nil else { return nil }
        if case .months = value { return nil }
        duration = value
        return next
    }

    private mutating func takeAllDay(_ index: Int) -> Int? {
        guard !isAllDay else { return nil }
        var next = word(index) == "на" ? index + 1 : index
        guard ["all", "whole", "весь", "целый"].contains(word(next)) else { return nil }
        next += word(next + 1) == "-" ? 2 : 1
        guard ["day", "день"].contains(word(next)), endsPhrase(next + 1) else { return nil }
        isAllDay = true
        return next + 1
    }

    // MARK: Repeats

    private mutating func takeRepeat(_ index: Int) -> Int? {
        var part: Daypart?
        guard let (found, next) = repeatRule(index, daypart: &part), endsPhrase(next) else { return nil }
        if let rule {
            // The first repeat wins, but the second may add the days: "Weekly sync every Tuesday".
            var withDays = rule
            withDays.byDay = found.byDay
            guard rule.frequency == .weekly, rule.byDay.isEmpty, !found.byDay.isEmpty else { return nil }
            self.rule = withDays
            return next
        }
        rule = found
        daypart = daypart ?? part
        return next
    }

    private func repeatRule(_ index: Int, daypart: inout Daypart?) -> (RecurrenceRule, Int)? {
        let single: RecurrenceRule.Frequency? = switch word(index) {
        case "daily", "ежедневно": .daily
        case "weekly", "еженедельно": .weekly
        case "monthly", "ежемесячно": .monthly
        case "yearly", "annually", "ежегодно": .yearly
        default: nil
        }
        if let single { return repeating(single, every: 1, next: index + 1) }

        if Words.every.contains(word(index)) {
            var next = index + 1
            if let part = Words.repeatedDayparts[word(next)] {
                daypart = part
                return repeating(.daily, every: 1, next: next + 1)
            }
            if let (days, end) = dayGroup(next) ?? weekdayList(next, in: Words.weekdays) { return (weekly(on: days), end) }
            var interval = 1
            if let count = number(next, digits: 1...2) { interval = count; next += 1 }
            else if word(next) == "other" { interval = 2; next += 1 }
            guard interval > 0, let unit = Words.units[word(next)] else { return nil }
            let frequency: RecurrenceRule.Frequency
            switch unit {
            case .day: frequency = .daily
            case .week: frequency = .weekly
            case .month: frequency = .monthly
            case .year: frequency = .yearly
            case .minute, .hour: return nil
            }
            return repeating(frequency, every: interval, next: next + 1)
        }

        // "on Mondays", «по будням», «по пн и ср»; the English plural also stands alone.
        let isRussian = word(index) == "по"
        let next = isRussian || word(index) == "on" ? index + 1 : index
        if ["weekdays", "weekends"].contains(word(next)) || isRussian, let (days, end) = dayGroup(next) { return (weekly(on: days), end) }
        let names = isRussian ? Words.weekdaysAfterPo : Words.pluralWeekdays
        return weekdayList(next, in: names).map { (weekly(on: $0.days), $0.next) }
    }

    /// A weekly rule may name its days: "every 2 weeks on Mon and Wed".
    private func repeating(_ frequency: RecurrenceRule.Frequency, every interval: Int, next: Int) -> (RecurrenceRule, Int) {
        var rule = RecurrenceRule(frequency: frequency)
        rule.interval = interval
        guard frequency == .weekly, ["on", "в", "во", "по"].contains(word(next)),
              let (days, end) = weekdayList(next + 1, in: Words.weekdays) ?? weekdayList(next + 1, in: Words.pluralWeekdays),
              endsPhrase(end) else { return (rule, next) }
        rule.byDay = weekly(on: days).byDay
        return (rule, end)
    }

    private func weekly(on days: Set<Int>) -> RecurrenceRule {
        var rule = RecurrenceRule(frequency: .weekly)
        // From Monday, the order the event editor writes them in.
        rule.byDay = days.sorted { ($0 + 5) % 7 < ($1 + 5) % 7 }.map { .init(weekday: $0) }
        return rule
    }

    private func dayGroup(_ index: Int) -> (days: Set<Int>, next: Int)? {
        switch word(index) {
        case "weekday", "weekdays", "будням": (Set(2...6), index + 1)
        case "будний" where word(index + 1) == "день": (Set(2...6), index + 2)
        case "weekend", "weekends", "выходным", "выходные": ([1, 7], index + 1)
        default: nil
        }
    }

    /// "mon", "mon, wed and fri", "mon-fri".
    private func weekdayList(_ index: Int, in names: [String: Int]) -> (days: Set<Int>, next: Int)? {
        guard let first = names[word(index)] else { return nil }
        if Words.dashes.contains(word(index + 1)), let last = names[word(index + 2)] {
            return (Set((0...(last - first + 7) % 7).map { (first - 1 + $0) % 7 + 1 }), index + 3)
        }
        var days: Set = [first]
        var next = index + 1
        while Words.and.contains(word(next)) {
            let following = word(next) == "," && Words.and.contains(word(next + 1)) ? next + 2 : next + 1
            guard let day = names[word(following)] else { break }
            days.insert(day)
            next = following + 1
        }
        return (days, next)
    }

    // MARK: Dates

    private mutating func takeDate(_ index: Int) -> Int? {
        guard day == nil, !isBlocked(index) else { return nil }
        var next = index
        while next < index + 3, Words.beforeDate.contains(word(next)) { next += 1 }
        if let (first, last, end) = dayRange(next), endsPhrase(end) {
            day = first; lastDay = last
            return end
        }
        guard let (found, end) = singleDay(next), endsPhrase(end) else { return nil }
        if end == next + 1, Words.doubtfulWeekdays.contains(word(next)), next == index, !isUsedBefore(index), !suggestsDate(end) {
            return nil
        }
        day = found
        if word(next) == "tonight" {
            isTonight = true
            daypart = daypart ?? .evening
        }
        return end
    }

    /// What follows a doubtful weekday makes it one: the end of the text, a number, "at", a part of the day.
    private func suggestsDate(_ index: Int) -> Bool {
        guard index < tokens.count else { return true }
        return tokens[index].kind != .word || Words.at.contains(word(index)) || Words.englishDayparts[word(index)] != nil
    }

    private func dayRange(_ index: Int) -> (first: DayReference, last: DayReference, next: Int)? {
        // «5–7 января»
        if let first = number(index, digits: 1...2), Words.untilDay.contains(word(index + 1)), let last = calendarDate(index + 2),
           number(index + 2, digits: 1...2) != nil, word(index + 3) != ".", first > 0 {
            switch last.day {
            case let .date(month, day) where first < day: return (.date(month: month, day: first), last.day, last.next)
            case let .day(day) where first < day.day:
                return (.day(CalendarDay(year: day.year, month: day.month, day: first)), last.day, last.next)
            default: break
            }
        }
        guard let first = singleDay(index), Words.untilDay.contains(word(first.next)) else { return nil }
        let second = first.next + 1
        if let last = singleDay(second) {
            switch (first.day, last.day) {
            case let (.day(from), .day(to)): return from < to ? (first.day, last.day, last.next) : nil
            case let (.date(month, day), .day(to)):
                // The year is written once, at the end.
                var from = CalendarDay(year: to.year, month: month, day: day)
                if to < from { from.year -= 1 }
                guard isValid(from) else { return nil }
                return (.day(from), last.day, last.next)
            default: return (first.day, last.day, last.next)
            }
        }
        // "Jan 5-7". With spaces around the dash the number is more likely something else.
        guard let number = plainNumber(second), !Words.dashes.contains(word(first.next)) || isGlued(second), endsPhrase(second + 1) else { return nil }
        switch first.day {
        case let .date(month, day) where day < number && number <= Self.longestMonth[month - 1]:
            if let (year, next) = year(second + 1) {
                let from = CalendarDay(year: year, month: month, day: day), to = CalendarDay(year: year, month: month, day: number)
                return isValid(from) && isValid(to) ? (.day(from), .day(to), next) : nil
            }
            return (first.day, .date(month: month, day: number), second + 1)
        default: return nil
        }
    }

    private func singleDay(_ index: Int) -> (day: DayReference, next: Int)? {
        switch word(index) {
        case "today", "tonight", "сегодня": return (.day(today), index + 1)
        case "tomorrow", "завтра": return (.day(today.adding(days: 1)), index + 1)
        case "послезавтра": return (.day(today.adding(days: 2)), index + 1)
        case "day" where word(index + 1) == "after" && word(index + 2) == "tomorrow": return (.day(today.adding(days: 2)), index + 3)
        default: break
        }
        if let date = calendarDate(index) {
            // "Jan 8, Friday": the weekday adds nothing.
            let next = word(date.next) == "," ? date.next + 1 : date.next
            return Words.weekdays[word(next)] != nil && endsPhrase(next + 1) ? (date.day, next + 1) : date
        }
        if let weekday = Words.weekdays[word(index)] {
            let next = word(index + 1) == "," ? index + 2 : index + 1
            if let date = calendarDate(next), endsPhrase(date.next) { return date }
            return (.weekday(weekday), index + 1)
        }
        guard let weekday = Words.weekdays[word(index + 1)] else { return nil }
        if Words.next.contains(word(index)) {
            let weekStart = today.adding(days: 7 - (self.weekday(of: today) - firstWeekday + 7) % 7)
            return (.day(weekStart.adding(days: (weekday - firstWeekday + 7) % 7)), index + 2)
        }
        if Words.this.contains(word(index)) {
            return (.day(today.adding(days: (weekday - self.weekday(of: today) + 7) % 7)), index + 2)
        }
        return nil
    }

    /// A day of a month: "Jan 5", "5th of January 2027", «5 янв», "2027-01-05", "05.01", "5.01.2027".
    private func calendarDate(_ index: Int) -> (day: DayReference, next: Int)? {
        if let month = Words.months[word(index)] {
            let dayIndex = word(index + 1) == "." ? index + 2 : index + 1
            guard let day = plainNumber(dayIndex) else { return nil }
            return date(month: month, day: day, yearAt: afterOrdinal(dayIndex + 1))
        }
        if let year = number(index, digits: 4...4), word(index + 1) == "-", let month = number(index + 2, digits: 2...2),
           word(index + 3) == "-", let day = number(index + 4, digits: 2...2), (index + 1...index + 4).allSatisfy(isGlued) {
            let date = CalendarDay(year: year, month: month, day: day)
            return isValid(date) ? (.day(date), index + 5) : nil
        }
        guard let day = number(index, digits: 1...2) else { return nil }
        if word(index + 1) == ".", isGlued(index + 1), isGlued(index + 2), let month = number(index + 2, digits: 2...2) {
            if word(index + 3) == ".", isGlued(index + 3), isGlued(index + 4), let year = number(index + 4, digits: 4...4) {
                let date = CalendarDay(year: year, month: month, day: day)
                return isValid(date) ? (.day(date), index + 5) : nil
            }
            // One digit is more likely a fraction or a version: "5.10".
            guard tokens[index].text.count == 2, (1...12).contains(month), (1...Self.longestMonth[month - 1]).contains(day) else { return nil }
            return (.date(month: month, day: day), index + 3)
        }
        var next = afterOrdinal(index + 1)
        if word(next) == "of" { next += 1 }
        guard let month = Words.months[word(next)] else { return nil }
        if word(next + 1) == ".", isGlued(next + 1), year(next + 2) != nil { next += 1 }
        return date(month: month, day: day, yearAt: next + 1)
    }

    private func date(month: Int, day: Int, yearAt index: Int) -> (day: DayReference, next: Int)? {
        guard (1...Self.longestMonth[month - 1]).contains(day) else { return nil }
        guard let (year, next) = year(index) else { return (.date(month: month, day: day), index) }
        let date = CalendarDay(year: year, month: month, day: day)
        return isValid(date) ? (.day(date), next) : nil
    }

    private func year(_ index: Int) -> (Int, next: Int)? {
        let start = word(index) == "," ? index + 1 : index
        guard let year = number(start, digits: 4...4), (1900...2200).contains(year), endsPhrase(start + 1) else { return nil }
        return (year, ["г", "года"].contains(word(start + 1)) && endsPhrase(start + 2) ? start + 2 : start + 1)
    }

    /// A number of up to two digits that is not the beginning of an hour: not "7pm" or "7:30".
    private func plainNumber(_ index: Int) -> Int? {
        guard let value = number(index, digits: 1...2), value > 0, meridiem(index + 1) == nil,
              !(word(index + 1) == ":" && isGlued(index + 2)) else { return nil }
        return value
    }

    private func afterOrdinal(_ index: Int) -> Int {
        isGlued(index) && ["st", "nd", "rd", "th"].contains(word(index)) ? index + 1 : index
    }

    private static let longestMonth = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

    private func isValid(_ day: CalendarDay) -> Bool { day.year > 0 && day.adding(days: 0) == day }

    private func weekday(of day: CalendarDay) -> Int {
        CalendarDay.calendar(.gmt).component(.weekday, from: day.start(in: .gmt))
    }

    // MARK: Hours

    private struct ClockMatch {
        var clock: Clock
        var next: Int
        /// Certainly an hour, even without a preposition.
        var isClear: Bool
    }

    private mutating func takeTime(_ index: Int) -> Int? {
        guard clock == nil, instant == nil, !isBlocked(index) else { return nil }
        var next = Words.starting.contains(word(index)) ? index + 1 : index
        let lead = word(next)
        let hasAt = Words.at.contains(lead), hasFrom = Words.from.contains(lead)
        if hasAt || hasFrom || Words.beforeClearTime.contains(lead) { next += 1 }
        guard let start = clock(next, hasLead: next > index) else { return nil }

        let separator = word(start.next), isDash = Words.dashes.contains(separator)
        if isDash || ["to", "till", "until", "до"].contains(separator) || (lead == "between" && separator == "and"),
           let end = clock(start.next + 1, hasLead: true, isEnd: true), endsPhrase(end.next),
           // A bare "2-3" is a range of hours only right after a date: "tomorrow 2-3", but "chapters 2-3".
           hasAt || hasFrom || start.isClear || end.isClear || isUsedBefore(index),
           // "Phase 2 - 3pm" is not a range, and neither is "at 5 - 7 guests".
           !isDash || isGlued(start.next + 1) || (end.isClear && (next > index || start.isClear || isUsedBefore(index))),
           start.clock.style == .ambiguous || end.clock.style == .ambiguous || start.clock.minutes != end.clock.minutes {
            clock = ClockSpan(start: start.clock, end: end.clock)
            return end.next
        }
        guard hasAt || start.isClear, endsPhrase(start.next) else { return nil }
        clock = ClockSpan(start: start.clock)
        return start.next
    }

    /// - Parameter hasLead: a preposition precedes: «в 3 дня» is an hour, «3 дня» is a length.
    private func clock(_ index: Int, hasLead: Bool, isEnd: Bool = false) -> ClockMatch? {
        switch word(index) {
        case "noon", "полдень", "полудня": return ClockMatch(clock: Clock(hour: 12, style: .literal), next: index + 1, isClear: true)
        case "midnight", "полночь", "полуночи": return ClockMatch(clock: Clock(hour: 0, style: .literal), next: index + 1, isClear: true)
        case "час":
            // «раз в час», «в час пик»
            guard hasLead, word(index - 2) != "раз", word(index + 1) != "пик" else { return nil }
            return withDaypart(ClockMatch(clock: Clock(hour: 1, style: .ambiguous), next: index + 1, isClear: false), hasLead: true)
        default: break
        }
        guard let hour = number(index, digits: 1...2), hour <= (isEnd ? 24 : 23) else { return nil }
        let isAmbiguous = (1...12).contains(hour) && !tokens[index].text.hasPrefix("0")
        var match = ClockMatch(clock: Clock(hour: hour % 24, style: isAmbiguous ? .ambiguous : .literal), next: index + 1, isClear: false)
        if word(match.next) == ":", isGlued(match.next), isGlued(match.next + 1), let minute = number(match.next + 1, digits: 2...2) {
            guard minute < 60, hour < 24 || minute == 0 else { return nil }
            match.clock.minute = minute
            match.next += 2
            match.isClear = true
        } else if word(match.next) == "o'clock" {
            match.next += 1
            match.isClear = true
        } else if hasLead, ["ч", "час", "часа", "часов"].contains(word(match.next)) {
            match.next += 1
            if let minute = number(match.next, digits: 1...2), minute < 60, Words.units[word(match.next + 1)] == .minute {
                match.clock.minute = minute
                match.next += 2
            }
        }
        if (1...12).contains(hour), let (isPM, next) = meridiem(match.next) {
            return ClockMatch(clock: Clock(hour: hour % 12 + (isPM ? 12 : 0), minute: match.clock.minute, style: .marked), next: next, isClear: true)
        }
        return withDaypart(match, hasLead: hasLead)
    }

    /// «7 вечера», "7 in the evening", "11 at night".
    private func withDaypart(_ match: ClockMatch, hasLead: Bool) -> ClockMatch {
        var part: Daypart?
        var next = match.next + 1
        if let russian = Words.hourDayparts[word(match.next)], hasLead || russian != .afternoon {
            part = russian
        } else if word(match.next) == "in", word(match.next + 1) == "the" {
            part = Words.englishDayparts[word(match.next + 2)]
            next = match.next + 3
        } else if word(match.next) == "at", word(match.next + 1) == "night" {
            part = .night
            next = match.next + 2
        }
        guard let part else { return match }
        let isAmbiguous = match.clock.style == .ambiguous
        let hour = isAmbiguous ? part.hour(match.clock.hour) : match.clock.hour
        return ClockMatch(clock: Clock(hour: hour, minute: match.clock.minute, style: isAmbiguous ? .marked : .literal), next: next, isClear: true)
    }

    private mutating func takeDaypart(_ index: Int) -> Int? {
        guard daypart == nil, instant == nil else { return nil }
        if let part = Words.russianDayparts[word(index)] {
            guard word(index + 1) != "рождения", endsPhrase(index + 1) else { return nil }
            daypart = part
            return index + 1
        }
        let isThis = word(index) == "this"
        let lead = word(index) == "in" && word(index + 1) == "the" ? 2 : isThis || word(index) == "at" ? 1 : 0
        guard let part = Words.englishDayparts[word(index + lead)], endsPhrase(index + lead + 1) else { return nil }
        // Without a preposition the word may belong to the title: "Morning run", "Good evening", "Game night".
        let isLast = index + 1 == tokens.count && part != .night && index > 0 && word(index - 1) != "good"
        guard lead > 0 || isUsedBefore(index) || isLast else { return nil }
        daypart = part
        if isThis, day == nil { day = .day(today) }
        return index + lead + 1
    }

    // MARK: Putting it together

    mutating func result(defaultDuration: TimeInterval) -> QuickAddResult {
        let location = takeLocation()
        return QuickAddResult(
            title: title(), time: time(defaultDuration: defaultDuration), location: location, recurrence: recurrence(),
            recognized: phrases.sorted { $0.lowerBound < $1.lowerBound }
                .map { tokens[$0.lowerBound].range.lowerBound..<tokens[$0.upperBound - 1].range.upperBound },
            hasExplicitDate: day != nil, hasExplicitTime: clock != nil || daypart != nil || instant != nil)
    }

    /// A word that stayed in the title still tells which seven o'clock "Morning run at 7" means.
    private var titleDaypart: Daypart? {
        for index in tokens.indices where !isUsed[index] && word(index) != "night" {
            if let part = Words.englishDayparts[word(index)] { return part }
        }
        return nil
    }

    private func time(defaultDuration: TimeInterval) -> EventTime {
        let hours = clock?.resolved(hint: daypart ?? titleDaypart) ?? daypart.map { ($0.defaultHour * 60, nil) }
        var length = defaultDuration
        var extraDays = 0
        var hasLength = false
        switch duration {
        case let .seconds(seconds): length = seconds; hasLength = true
        case let .days(days): extraDays = days
        case .months, nil: break
        }

        if isAllDay || (instant == nil && hours == nil && !hasLength && (day != nil || rule != nil || extraDays > 0)) {
            let first = firstDay(at: nil)
            return .allDay(start: first, end: extraDays > 0 ? first.adding(days: extraDays) : finalDay(from: first).adding(days: 1))
        }

        var start: Date
        var end: Date?
        if let instant {
            start = instant
        } else if let hours {
            var first = firstDay(at: hours.0)
            // "Today at midnight" is the coming one, and tonight lasts until morning.
            if case .day(today) = day, hours.0 == 0 || (isTonight && hours.0 < 5 * 60) { first = first.adding(days: 1) }
            start = date(first, minutes: hours.0)
            let last = finalDay(from: first)
            if let finish = hours.1 {
                end = date(last, minutes: finish)
                // The clocks went forward in between and swallowed the event.
                if end! <= start { end = start.addingTimeInterval(Double(finish - hours.0) * 60) }
            } else if first < last {
                end = date(last, minutes: hours.0).addingTimeInterval(length)
            }
        } else {
            let first = firstDay(at: 9 * 60)
            let nextHour = CalendarDay.calendar(zone).dateInterval(of: .hour, for: now)?.end ?? now
            start = (day == nil && rule == nil) || first == today ? nextHour : date(first, minutes: 9 * 60)
        }
        if hasLength { end = nil }
        var finish = end ?? start.addingTimeInterval(length)
        if extraDays > 0 { finish = CalendarDay.calendar(zone).date(byAdding: .day, value: extraDays, to: start) ?? finish }
        return .timed(start: start, end: finish, timeZone: zone.identifier)
    }

    /// An hour the clocks skip becomes the one after it.
    private func date(_ day: CalendarDay, minutes: Int) -> Date {
        let day = day.adding(days: minutes / (24 * 60)), minutes = minutes % (24 * 60)
        let parts = DateComponents(year: day.year, month: day.month, day: day.day, hour: minutes / 60, minute: minutes % 60)
        return CalendarDay.calendar(zone).date(from: parts) ?? day.start(in: zone)
    }

    /// - Parameter minutes: when the event starts, nil for an all-day one.
    private func firstDay(at minutes: Int?) -> CalendarDay {
        let isAhead = minutes.map { date(today, minutes: $0) > now }
        let found: CalendarDay
        switch day {
        case let .day(day): found = day
        case let .weekday(weekday):
            let distance = (weekday - self.weekday(of: today) + 7) % 7
            found = today.adding(days: distance == 0 && isAhead != true ? 7 : distance)
        case let .date(month, day): found = nearest(month: month, day: day)
        case nil:
            // A repeat on certain days counts like a bare weekday; anything else can start today.
            let startsToday = isAhead ?? (rule?.byDay.isEmpty ?? true)
            found = startsToday ? today : today.adding(days: 1)
        }
        guard let days = rule?.byDay, !days.isEmpty else { return found }
        return (0..<7).lazy.map { found.adding(days: $0) }.first { day in days.contains { $0.weekday == weekday(of: day) } } ?? found
    }

    /// The nearest such date that is not over; a range counts as long as its last day is ahead.
    private func nearest(month: Int, day: Int) -> CalendarDay {
        // 29 February can be eight years away.
        for year in (today.year - (lastDay == nil ? 0 : 1))...(today.year + 8) {
            let candidate = CalendarDay(year: year, month: month, day: day)
            if isValid(candidate), finalDay(from: candidate) >= today { return candidate }
        }
        return today
    }

    private func finalDay(from first: CalendarDay) -> CalendarDay {
        switch lastDay {
        case nil: return first
        case let .day(day): return max(first, day)
        case let .weekday(weekday): return first.adding(days: (weekday - self.weekday(of: first) + 6) % 7 + 1)
        case let .date(month, day):
            return (first.year...first.year + 8).lazy.map { CalendarDay(year: $0, month: month, day: day) }
                .first { isValid($0) && $0 >= first } ?? first
        }
    }

    private func recurrence() -> [String] {
        guard let rule else { return [] }
        let names = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
        var parts = ["FREQ=\(rule.frequency.rawValue)"]
        if rule.interval > 1 { parts.append("INTERVAL=\(rule.interval)") }
        if !rule.byDay.isEmpty { parts.append("BYDAY=" + rule.byDay.map { names[$0.weekday - 1] }.joined(separator: ",")) }
        // Where the week begins matters only when weeks are skipped and hold several days; Monday is the default.
        if rule.interval > 1, rule.byDay.count > 1, firstWeekday != 2, (1...7).contains(firstWeekday) {
            parts.append("WKST=\(names[firstWeekday - 1])")
        }
        return ["RRULE:" + parts.joined(separator: ";")]
    }

    // MARK: Place and title

    private mutating func takeLocation() -> String? {
        guard let (place, phrase) = markedPlace() ?? trailingPlace() else { return nil }
        for index in phrase { isUsed[index] = true }
        phrases.append(phrase)
        return place
    }

    /// "@ Place", up to the next recognized phrase or the end. "@name" is not a place.
    private func markedPlace() -> (String, Range<Int>)? {
        for index in tokens.indices where !isUsed[index] && tokens[index].text == "@" && !isGlued(index) && !isGlued(index + 1) {
            var end = tokens[(index + 1)...].indices.first { isUsed[$0] } ?? tokens.count
            while end > index + 1, tokens[end - 1].kind == .symbol, [",", ".", ";", ":", "(", "-", "–", "—"].contains(word(end - 1)) { end -= 1 }
            guard end > index + 1 else { continue }
            return (source(index + 1..<end), index..<end)
        }
        return nil
    }

    /// A preposition and up to five capitalized words that end the text, recognized phrases aside. Anything less certain
    /// stays in the title: a lowercase word, a month, a code like "Q3".
    private func trailingPlace() -> (String, Range<Int>)? {
        var end = tokens.count
        while end > 0, isUsed[end - 1] || [",", ".", "!"].contains(word(end - 1)) { end -= 1 }
        var index = end - 1
        while index > 0, end - index <= 6, !isUsed[index] {
            let token = tokens[index]
            if Words.places.contains(token.text), !token.isCapitalized {
                guard index + 1 < end, tokens[index + 1].kind == .word, tokens[..<index].indices.contains(where: { !isUsed[$0] }) else { return nil }
                return (source(index + 1..<end), index..<end)
            }
            switch token.kind {
            case .word: guard token.isCapitalized, Words.months[token.text] == nil, Words.weekdays[token.text] == nil else { return nil }
            case .number: guard !token.isGlued else { return nil }
            case .symbol: guard token.text == "-", token.isGlued, isGlued(index + 1) else { return nil }
            }
            index -= 1
        }
        return nil
    }

    private func source(_ range: Range<Int>) -> String {
        text[tokens[range.lowerBound].range.lowerBound..<tokens[range.upperBound - 1].range.upperBound]
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func title() -> String {
        var isDropped = isUsed
        for phrase in phrases {
            // Punctuation that belonged to the phrase goes with it, and so do brackets around it.
            if phrase.lowerBound > 0, word(phrase.lowerBound - 1) == "(", word(phrase.upperBound) == ")" {
                isDropped[phrase.lowerBound - 1] = true
                isDropped[phrase.upperBound] = true
            }
            var index = phrase.upperBound
            while isGlued(index), [",", ".", ";", ":", "!"].contains(word(index)) { isDropped[index] = true; index += 1 }
        }
        var words: [Substring] = []
        var index = 0
        while index < tokens.count {
            guard !isDropped[index] else { index += 1; continue }
            let first = index
            while index < tokens.count, !isDropped[index] { index += 1 }
            words += text[tokens[first].range.lowerBound..<tokens[index - 1].range.upperBound].split(whereSeparator: \.isWhitespace)
        }
        guard !phrases.isEmpty else { return words.joined(separator: " ") }

        let loose: Set<Character> = [",", ";", ":", "-", "–", "—"]
        words = Array(words.drop { $0.allSatisfy(loose.contains) })
        while var last = words.popLast() {
            while let character = last.last, loose.contains(character) { last.removeLast() }
            if last.isEmpty || Words.dangling.contains(last.lowercased()) { continue }
            words.append(last)
            break
        }
        return words.joined(separator: " ")
    }
}
