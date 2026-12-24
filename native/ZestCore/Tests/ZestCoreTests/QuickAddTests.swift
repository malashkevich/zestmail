import Foundation
import Testing
@testable import ZestCore

/// One line of a table.
struct QuickAddCase: Sendable, CustomTestStringConvertible {
    var text: String
    var title: String
    /// "2026-12-17 13:00-14:00", with a date before the end if it is another day; "2026-12-17" or
    /// "2026-12-17..2026-12-19" for all-day events, the last day included.
    var time: String
    var place: String?
    var rule: String?

    init(_ text: String, _ title: String, _ time: String, at place: String? = nil, rule: String? = nil) {
        self.text = text; self.title = title; self.time = time; self.place = place; self.rule = rule
    }

    var testDescription: String { text }
}

struct QuickAddTests {
    private static let berlin = TimeZone(identifier: "Europe/Berlin")!

    /// Wednesday unless said otherwise.
    private func parse(_ text: String, now: String = "20261216T100000", zone: TimeZone = berlin, firstWeekday: Int = 2,
                       duration: TimeInterval = 3600) -> QuickAddResult? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.firstWeekday = firstWeekday
        return QuickAdd.parse(text, now: ICalDate.instant(now, zone: zone)!, calendar: calendar, defaultDuration: duration)
    }

    private func describe(_ time: EventTime?, zone: TimeZone = berlin) -> String {
        switch time {
        case nil: return "nil"
        case let .allDay(start, end):
            let last = end.adding(days: -1)
            return start == last ? start.iso : "\(start.iso)..\(last.iso)"
        case let .timed(start, end, name):
            #expect(name == zone.identifier)
            let hour = { (date: Date) in
                let parts = CalendarDay.calendar(zone).dateComponents([.hour, .minute], from: date)
                return String(format: "%02d:%02d", parts.hour!, parts.minute!)
            }
            let first = CalendarDay(start, in: zone), last = CalendarDay(end, in: zone)
            return "\(first.iso) \(hour(start))-" + (first == last ? "" : "\(last.iso) ") + hour(end)
        }
    }

    private func check(_ item: QuickAddCase) throws {
        let result = try #require(parse(item.text))
        #expect(result.title == item.title)
        #expect(describe(result.time) == item.time)
        #expect(result.location == item.place)
        #expect(result.recurrence == (item.rule.map { ["RRULE:\($0)"] } ?? []))
    }

    // MARK: Tables

    @Test(arguments: [
        QuickAddCase("Lunch with Anna tomorrow at 1pm", "Lunch with Anna", "2026-12-17 13:00-14:00"),
        QuickAddCase("Обед с Аней завтра в 13", "Обед с Аней", "2026-12-17 13:00-14:00"),
        QuickAddCase("Call Ben today at 5pm", "Call Ben", "2026-12-16 17:00-18:00"),
        QuickAddCase("Созвон сегодня в 17:00", "Созвон", "2026-12-16 17:00-18:00"),
        QuickAddCase("Movie tonight", "Movie", "2026-12-16 19:00-20:00"),
        QuickAddCase("Movie tonight at 9", "Movie", "2026-12-16 21:00-22:00"),
        QuickAddCase("Movie tonight at 1", "Movie", "2026-12-17 01:00-02:00"),
        QuickAddCase("Trip day after tomorrow", "Trip", "2026-12-18"),
        QuickAddCase("Trip the day after tomorrow at 9am", "Trip", "2026-12-18 09:00-10:00"),
        QuickAddCase("Врач послезавтра в 9 утра", "Врач", "2026-12-18 09:00-10:00"),
        QuickAddCase("Report in 3 days", "Report", "2026-12-19"),
        QuickAddCase("Report in 2 weeks at 10:00", "Report", "2026-12-30 10:00-11:00"),
        QuickAddCase("Отчёт через 3 дня", "Отчёт", "2026-12-19"),
        QuickAddCase("Отчёт через неделю", "Отчёт", "2026-12-23"),
        QuickAddCase("Отчёт через 2 недели в 15:00", "Отчёт", "2026-12-30 15:00-16:00"),
        QuickAddCase("Осмотр через месяц", "Осмотр", "2027-01-16"),
        QuickAddCase("Break in 2 hours", "Break", "2026-12-16 12:00-13:00"),
        QuickAddCase("Перерыв через полчаса на 15 минут", "Перерыв", "2026-12-16 10:30-10:45"),
    ])
    func relativeDays(_ item: QuickAddCase) throws { try check(item) }

    @Test(arguments: [
        QuickAddCase("Review monday", "Review", "2026-12-21"),
        QuickAddCase("Review mon 10am", "Review", "2026-12-21 10:00-11:00"),
        QuickAddCase("Review on Friday at 11", "Review", "2026-12-18 11:00-12:00"),
        QuickAddCase("Brunch sun 11am", "Brunch", "2026-12-20 11:00-12:00"),
        QuickAddCase("Review next friday", "Review", "2026-12-25"),
        QuickAddCase("Review this friday", "Review", "2026-12-18"),
        QuickAddCase("Отчёт в понедельник", "Отчёт", "2026-12-21"),
        QuickAddCase("Отчёт пн 10:00", "Отчёт", "2026-12-21 10:00-11:00"),
        QuickAddCase("Кино в пятницу в 19:30", "Кино", "2026-12-18 19:30-20:30"),
        QuickAddCase("Кино во вторник", "Кино", "2026-12-22"),
        QuickAddCase("Кино в следующую пятницу", "Кино", "2026-12-25"),
        QuickAddCase("Кино в эту субботу", "Кино", "2026-12-19"),
        QuickAddCase("Кино в воскресенье вечером", "Кино", "2026-12-20 19:00-20:00"),
        // Today is Wednesday, 10:00.
        QuickAddCase("Standup wednesday at 11", "Standup", "2026-12-16 11:00-12:00"),
        QuickAddCase("Standup wednesday at 9", "Standup", "2026-12-23 09:00-10:00"),
        QuickAddCase("Standup wednesday", "Standup", "2026-12-23"),
        QuickAddCase("Планёрка в среду в 12", "Планёрка", "2026-12-16 12:00-13:00"),
        QuickAddCase("Планёрка в среду", "Планёрка", "2026-12-23"),
    ])
    func weekdays(_ item: QuickAddCase) throws { try check(item) }

    @Test(arguments: [
        QuickAddCase("Dentist Jan 5", "Dentist", "2027-01-05"),
        QuickAddCase("Dentist 5 Jan", "Dentist", "2027-01-05"),
        QuickAddCase("Dentist on January 5th at 3pm", "Dentist", "2027-01-05 15:00-16:00"),
        QuickAddCase("Dentist on the 5th of January", "Dentist", "2027-01-05"),
        QuickAddCase("Dentist Jan. 5, 2028", "Dentist", "2028-01-05"),
        QuickAddCase("Dentist Friday, Jan 8 at 10am", "Dentist", "2027-01-08 10:00-11:00"),
        QuickAddCase("Party Dec 31", "Party", "2026-12-31"),
        QuickAddCase("Party Dec 15", "Party", "2027-12-15"),
        QuickAddCase("Party Dec 16", "Party", "2026-12-16"),
        QuickAddCase("Leap party 29 Feb", "Leap party", "2028-02-29"),
        QuickAddCase("Врач 5 января", "Врач", "2027-01-05"),
        QuickAddCase("Врач 5 янв. в 10:30", "Врач", "2027-01-05 10:30-11:30"),
        QuickAddCase("Врач 5 января 2028 года", "Врач", "2028-01-05"),
        QuickAddCase("Врач в пятницу 8 января", "Врач", "2027-01-08"),
        QuickAddCase("Праздник 9 мая", "Праздник", "2027-05-09"),
        QuickAddCase("Release 2027-01-05", "Release", "2027-01-05"),
        QuickAddCase("Релиз 05.01", "Релиз", "2027-01-05"),
        QuickAddCase("Релиз 05.01.2028 в 14:00", "Релиз", "2028-01-05 14:00-15:00"),
    ])
    func dates(_ item: QuickAddCase) throws { try check(item) }

    @Test(arguments: [
        QuickAddCase("Tea 1pm", "Tea", "2026-12-16 13:00-14:00"),
        QuickAddCase("Tea 1 pm", "Tea", "2026-12-16 13:00-14:00"),
        QuickAddCase("Tea at 1:30 p.m.", "Tea", "2026-12-16 13:30-14:30"),
        QuickAddCase("Tea 13:00", "Tea", "2026-12-16 13:00-14:00"),
        QuickAddCase("Tea at 13", "Tea", "2026-12-16 13:00-14:00"),
        QuickAddCase("Tea at noon", "Tea", "2026-12-16 12:00-13:00"),
        QuickAddCase("Tea at midnight", "Tea", "2026-12-17 00:00-01:00"),
        QuickAddCase("Tea today at midnight", "Tea", "2026-12-17 00:00-01:00"),
        QuickAddCase("Tea at 5 o'clock", "Tea", "2026-12-16 17:00-18:00"),
        QuickAddCase("Tea at 7 in the morning", "Tea", "2026-12-17 07:00-08:00"),
        QuickAddCase("Чай в 13", "Чай", "2026-12-16 13:00-14:00"),
        QuickAddCase("Чай в 13:30", "Чай", "2026-12-16 13:30-14:30"),
        QuickAddCase("Чай в 9 утра", "Чай", "2026-12-17 09:00-10:00"),
        QuickAddCase("Чай в 3 дня", "Чай", "2026-12-16 15:00-16:00"),
        QuickAddCase("Чай в 7 вечера", "Чай", "2026-12-16 19:00-20:00"),
        QuickAddCase("Чай в 2 часа ночи", "Чай", "2026-12-17 02:00-03:00"),
        QuickAddCase("Чай в полдень", "Чай", "2026-12-16 12:00-13:00"),
        QuickAddCase("Чай в полночь", "Чай", "2026-12-17 00:00-01:00"),
        QuickAddCase("Чай в час", "Чай", "2026-12-16 13:00-14:00"),
        QuickAddCase("Чай в 14 часов 30 минут", "Чай", "2026-12-16 14:30-15:30"),
        // No am or pm.
        QuickAddCase("Tea at 7", "Tea", "2026-12-16 19:00-20:00"),
        QuickAddCase("Tea at 7:30", "Tea", "2026-12-16 19:30-20:30"),
        QuickAddCase("Tea at 07:30", "Tea", "2026-12-17 07:30-08:30"),
        QuickAddCase("Tea at 8", "Tea", "2026-12-17 08:00-09:00"),
        QuickAddCase("Tea at 11", "Tea", "2026-12-16 11:00-12:00"),
        QuickAddCase("Tea at 12", "Tea", "2026-12-16 12:00-13:00"),
        QuickAddCase("Чай в 7", "Чай", "2026-12-16 19:00-20:00"),
        QuickAddCase("Чай завтра утром в 7", "Чай", "2026-12-17 07:00-08:00"),
        QuickAddCase("Tea tomorrow evening at 8", "Tea", "2026-12-17 20:00-21:00"),
        QuickAddCase("Morning run at 7", "Morning run", "2026-12-17 07:00-08:00"),
        // Parts of the day.
        QuickAddCase("Tea tomorrow morning", "Tea", "2026-12-17 09:00-10:00"),
        QuickAddCase("Tea this afternoon", "Tea", "2026-12-16 13:00-14:00"),
        QuickAddCase("Tea in the evening", "Tea", "2026-12-16 19:00-20:00"),
        QuickAddCase("Tea friday night", "Tea", "2026-12-18 22:00-23:00"),
        QuickAddCase("Чай завтра утром", "Чай", "2026-12-17 09:00-10:00"),
        QuickAddCase("Чай днём", "Чай", "2026-12-16 13:00-14:00"),
        QuickAddCase("Чай вечером", "Чай", "2026-12-16 19:00-20:00"),
    ])
    func hours(_ item: QuickAddCase) throws { try check(item) }

    @Test(arguments: [
        QuickAddCase("Sync 2-3pm", "Sync", "2026-12-16 14:00-15:00"),
        QuickAddCase("Sync 11-1pm", "Sync", "2026-12-16 11:00-13:00"),
        QuickAddCase("Sync tomorrow 10-11", "Sync", "2026-12-17 10:00-11:00"),
        QuickAddCase("Встреча завтра 13-14", "Встреча", "2026-12-17 13:00-14:00"),
        QuickAddCase("Sync 2pm-3:30pm", "Sync", "2026-12-16 14:00-15:30"),
        QuickAddCase("Sync 2pm - 3pm", "Sync", "2026-12-16 14:00-15:00"),
        QuickAddCase("Sync from 14 to 15:30", "Sync", "2026-12-16 14:00-15:30"),
        QuickAddCase("Sync between 2 and 3pm", "Sync", "2026-12-16 14:00-15:00"),
        QuickAddCase("Work tomorrow from 9 to 5", "Work", "2026-12-17 09:00-17:00"),
        QuickAddCase("Work tomorrow from 7 to 3", "Work", "2026-12-17 07:00-15:00"),
        QuickAddCase("Встреча с 14 до 15:30", "Встреча", "2026-12-16 14:00-15:30"),
        QuickAddCase("Встреча с Аней завтра с 8 до 22", "Встреча с Аней", "2026-12-17 08:00-22:00"),
        QuickAddCase("Встреча с 10 утра до 6 вечера завтра", "Встреча", "2026-12-17 10:00-18:00"),
        QuickAddCase("Встреча 14:00-15:30", "Встреча", "2026-12-16 14:00-15:30"),
        QuickAddCase("Встреча 14:00–15:30", "Встреча", "2026-12-16 14:00-15:30"),
        QuickAddCase("Встреча 14:00 — 15:30", "Встреча", "2026-12-16 14:00-15:30"),
        QuickAddCase("Party friday 10pm-2am", "Party", "2026-12-18 22:00-2026-12-19 02:00"),
        QuickAddCase("Смена с 22:00 до 06:00", "Смена", "2026-12-16 22:00-2026-12-17 06:00"),
        QuickAddCase("Смена с 20 до 24", "Смена", "2026-12-16 20:00-2026-12-17 00:00"),
        QuickAddCase("Sync at 2pm for 45 min", "Sync", "2026-12-16 14:00-14:45"),
        QuickAddCase("Sync at 2pm for 2 hours", "Sync", "2026-12-16 14:00-16:00"),
        QuickAddCase("Sync at 2pm for 1.5h", "Sync", "2026-12-16 14:00-15:30"),
        QuickAddCase("Sync at 2pm for 1h30m", "Sync", "2026-12-16 14:00-15:30"),
        QuickAddCase("Sync at 2pm for half an hour", "Sync", "2026-12-16 14:00-14:30"),
        QuickAddCase("Встреча в 14 на 45 минут", "Встреча", "2026-12-16 14:00-14:45"),
        QuickAddCase("Встреча в 14 на 2 часа", "Встреча", "2026-12-16 14:00-16:00"),
        QuickAddCase("Встреча в 14 на полчаса", "Встреча", "2026-12-16 14:00-14:30"),
        QuickAddCase("Встреча в 14 на час", "Встреча", "2026-12-16 14:00-15:00"),
        QuickAddCase("Встреча в 14 на полтора часа", "Встреча", "2026-12-16 14:00-15:30"),
        // A length without an hour.
        QuickAddCase("Sync tomorrow for 45 min", "Sync", "2026-12-17 09:00-09:45"),
        QuickAddCase("Встреча сегодня на 2 часа", "Встреча", "2026-12-16 11:00-13:00"),
    ])
    func rangesAndDurations(_ item: QuickAddCase) throws { try check(item) }

    @Test(arguments: [
        QuickAddCase("Offsite tomorrow all day", "Offsite", "2026-12-17"),
        QuickAddCase("All-day offsite", "offsite", "2026-12-16"),
        QuickAddCase("Выезд завтра весь день", "Выезд", "2026-12-17"),
        QuickAddCase("Выезд на весь день в пятницу", "Выезд", "2026-12-18"),
        QuickAddCase("Conference Jan 5-7", "Conference", "2027-01-05..2027-01-07"),
        QuickAddCase("Conference from Jan 5 to Jan 7", "Conference", "2027-01-05..2027-01-07"),
        QuickAddCase("Conference 5-7 January 2028", "Conference", "2028-01-05..2028-01-07"),
        QuickAddCase("Conference from monday to wednesday", "Conference", "2026-12-21..2026-12-23"),
        QuickAddCase("Conference mon-wed", "Conference", "2026-12-21..2026-12-23"),
        QuickAddCase("Conference on Jan 5 for 3 days", "Conference", "2027-01-05..2027-01-07"),
        QuickAddCase("Отпуск 5–7 января", "Отпуск", "2027-01-05..2027-01-07"),
        QuickAddCase("Отпуск с 5 по 7 января", "Отпуск", "2027-01-05..2027-01-07"),
        QuickAddCase("Отпуск с 30 декабря по 2 января", "Отпуск", "2026-12-30..2027-01-02"),
        QuickAddCase("Отпуск 30 декабря – 2 января 2028", "Отпуск", "2027-12-30..2028-01-02"),
        QuickAddCase("Отпуск с понедельника по среду", "Отпуск", "2026-12-21..2026-12-23"),
        QuickAddCase("Отпуск 28.12-03.01", "Отпуск", "2026-12-28..2027-01-03"),
        // Under way, so not next year's.
        QuickAddCase("Отпуск 14–20 декабря", "Отпуск", "2026-12-14..2026-12-20"),
        QuickAddCase("Fair Jan 5-7 10:00-18:00", "Fair", "2027-01-05 10:00-2027-01-07 18:00"),
    ])
    func allDay(_ item: QuickAddCase) throws { try check(item) }

    @Test(arguments: [
        QuickAddCase("Lunch @ Cafe Roma tomorrow at 1pm", "Lunch", "2026-12-17 13:00-14:00", at: "Cafe Roma"),
        QuickAddCase("Lunch tomorrow @ the corner bar, Berlin", "Lunch", "2026-12-17", at: "the corner bar, Berlin"),
        QuickAddCase("Обед завтра в 13 @ кафе Рома", "Обед", "2026-12-17 13:00-14:00", at: "кафе Рома"),
        QuickAddCase("Lunch tomorrow at 1pm at Cafe Roma", "Lunch", "2026-12-17 13:00-14:00", at: "Cafe Roma"),
        QuickAddCase("Lunch in Berlin tomorrow", "Lunch", "2026-12-17", at: "Berlin"),
        QuickAddCase("Обед завтра в 13 в Праге", "Обед", "2026-12-17 13:00-14:00", at: "Праге"),
        QuickAddCase("Встреча на Невском в пятницу", "Встреча", "2026-12-18", at: "Невском"),
        // Not certain enough.
        QuickAddCase("Meeting in person tomorrow", "Meeting in person", "2026-12-17"),
        QuickAddCase("Lunch at Anna's place tomorrow", "Lunch at Anna's place", "2026-12-17"),
        QuickAddCase("Plan launch in Q3 tomorrow", "Plan launch in Q3", "2026-12-17"),
        QuickAddCase("Прогулка в парке завтра", "Прогулка в парке", "2026-12-17"),
        QuickAddCase("Ping @anna tomorrow", "Ping @anna", "2026-12-17"),
        QuickAddCase("Tea @ 5pm", "Tea", "2026-12-16 17:00-18:00"),
    ])
    func places(_ item: QuickAddCase) throws { try check(item) }

    @Test(arguments: [
        QuickAddCase("Pills every day at 11", "Pills", "2026-12-16 11:00-12:00", rule: "FREQ=DAILY"),
        QuickAddCase("Pills every day at 9am", "Pills", "2026-12-17 09:00-10:00", rule: "FREQ=DAILY"),
        QuickAddCase("Pills daily", "Pills", "2026-12-16", rule: "FREQ=DAILY"),
        QuickAddCase("Pills every morning", "Pills", "2026-12-17 09:00-10:00", rule: "FREQ=DAILY"),
        QuickAddCase("Standup every weekday at 9:15", "Standup", "2026-12-17 09:15-10:15", rule: "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"),
        QuickAddCase("Review every week on friday at 3pm", "Review", "2026-12-18 15:00-16:00", rule: "FREQ=WEEKLY;BYDAY=FR"),
        QuickAddCase("Review weekly tomorrow", "Review", "2026-12-17", rule: "FREQ=WEEKLY"),
        QuickAddCase("Review every monday at 10am", "Review", "2026-12-21 10:00-11:00", rule: "FREQ=WEEKLY;BYDAY=MO"),
        QuickAddCase("Review every wednesday at 10:30", "Review", "2026-12-16 10:30-11:30", rule: "FREQ=WEEKLY;BYDAY=WE"),
        QuickAddCase("Weekly sync every tuesday at 3pm", "sync", "2026-12-22 15:00-16:00", rule: "FREQ=WEEKLY;BYDAY=TU"),
        QuickAddCase("Gym on mondays and thursdays 18:00", "Gym", "2026-12-17 18:00-19:00", rule: "FREQ=WEEKLY;BYDAY=MO,TH"),
        QuickAddCase("Gym every mon and wed at 9", "Gym", "2026-12-21 09:00-10:00", rule: "FREQ=WEEKLY;BYDAY=MO,WE"),
        QuickAddCase("Gym every sun, mon, and wed", "Gym", "2026-12-20", rule: "FREQ=WEEKLY;BYDAY=MO,WE,SU"),
        QuickAddCase("Retro every 2 weeks from Jan 5", "Retro", "2027-01-05", rule: "FREQ=WEEKLY;INTERVAL=2"),
        // 5 January is a Tuesday.
        QuickAddCase("Retro every monday from Jan 5", "Retro", "2027-01-11", rule: "FREQ=WEEKLY;BYDAY=MO"),
        QuickAddCase("Rent monthly Jan 1", "Rent", "2027-01-01", rule: "FREQ=MONTHLY"),
        QuickAddCase("Ben's birthday May 3 yearly", "Ben's birthday", "2027-05-03", rule: "FREQ=YEARLY"),
        QuickAddCase("Таблетки каждый день в 11", "Таблетки", "2026-12-16 11:00-12:00", rule: "FREQ=DAILY"),
        QuickAddCase("Таблетки ежедневно в 9", "Таблетки", "2026-12-17 09:00-10:00", rule: "FREQ=DAILY"),
        QuickAddCase("Зарядка по будням в 8 утра", "Зарядка", "2026-12-17 08:00-09:00", rule: "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"),
        QuickAddCase("Отчёт каждую неделю", "Отчёт", "2026-12-16", rule: "FREQ=WEEKLY"),
        QuickAddCase("Отчёт еженедельно в пятницу", "Отчёт", "2026-12-18", rule: "FREQ=WEEKLY;BYDAY=FR"),
        QuickAddCase("Отчёт каждый понедельник в 10", "Отчёт", "2026-12-21 10:00-11:00", rule: "FREQ=WEEKLY;BYDAY=MO"),
        QuickAddCase("Зал по понедельникам и средам в 19", "Зал", "2026-12-16 19:00-20:00", rule: "FREQ=WEEKLY;BYDAY=MO,WE"),
        QuickAddCase("Ретро каждые 2 недели в 15:00", "Ретро", "2026-12-16 15:00-16:00", rule: "FREQ=WEEKLY;INTERVAL=2"),
        QuickAddCase("Аренда ежемесячно с 1 января", "Аренда", "2027-01-01", rule: "FREQ=MONTHLY"),
        QuickAddCase("Аренда каждый месяц", "Аренда", "2026-12-16", rule: "FREQ=MONTHLY"),
        QuickAddCase("День рождения Ани 3 мая каждый год", "День рождения Ани", "2027-05-03", rule: "FREQ=YEARLY"),
    ])
    func repeats(_ item: QuickAddCase) throws { try check(item) }

    @Test(arguments: [
        // Case, spaces, punctuation, ё.
        QuickAddCase("LUNCH TOMORROW AT 1PM", "LUNCH", "2026-12-17 13:00-14:00"),
        QuickAddCase("  Lunch   with  Anna   tomorrow   at   1pm  ", "Lunch with Anna", "2026-12-17 13:00-14:00"),
        QuickAddCase("Lunch, tomorrow, 1pm, with Anna.", "Lunch, with Anna.", "2026-12-17 13:00-14:00"),
        QuickAddCase("Tomorrow: lunch!", "lunch!", "2026-12-17"),
        QuickAddCase("Завтра — обед", "обед", "2026-12-17"),
        QuickAddCase("Lunch (tomorrow) with Anna", "Lunch with Anna", "2026-12-17"),
        QuickAddCase("ЗАВТРА ДНЕМ чай", "чай", "2026-12-17 13:00-14:00"),
        QuickAddCase("Check in tomorrow", "Check in", "2026-12-17"),
        QuickAddCase("tomorrow 5pm", "", "2026-12-17 17:00-18:00"),
        // Both languages at once.
        QuickAddCase("Sync с Аней tomorrow в 15", "Sync с Аней", "2026-12-17 15:00-16:00"),
        QuickAddCase("Созвон on friday at 3pm на полчаса", "Созвон", "2026-12-18 15:00-15:30"),
        // Words that only contain a date word, or are not used as one. Nothing is recognized: the next full hour.
        QuickAddCase("Mayfair walk", "Mayfair walk", "2026-12-16 11:00-12:00"),
        QuickAddCase("A sunny Marketing Monitor", "A sunny Marketing Monitor", "2026-12-16 11:00-12:00"),
        QuickAddCase("Mar report for March", "Mar report for March", "2026-12-16 11:00-12:00"),
        QuickAddCase("Sun exposure study", "Sun exposure study", "2026-12-16 11:00-12:00"),
        QuickAddCase("Fix zoom.us/today and today.com", "Fix zoom.us/today and today.com", "2026-12-16 11:00-12:00"),
        QuickAddCase("Chapters 2-3", "Chapters 2-3", "2026-12-16 11:00-12:00"),
        QuickAddCase("Version 5.10", "Version 5.10", "2026-12-16 11:00-12:00"),
        QuickAddCase("Party 12/31", "Party 12/31", "2026-12-16 11:00-12:00"),
        QuickAddCase("Party Feb 30", "Party Feb 30", "2026-12-16 11:00-12:00"),
        QuickAddCase("Dinner for 2 people", "Dinner for 2 people", "2026-12-16 11:00-12:00"),
        QuickAddCase("Good morning", "Good morning", "2026-12-16 11:00-12:00"),
        QuickAddCase("С днём рождения", "С днём рождения", "2026-12-16 11:00-12:00"),
        QuickAddCase("Notes after 5pm until friday", "Notes after 5pm until friday", "2026-12-16 11:00-12:00"),
        // The first date and time win.
        QuickAddCase("Tomorrow plan monday 5pm or 6pm", "plan monday or 6pm", "2026-12-17 17:00-18:00"),
    ])
    func textAroundPhrases(_ item: QuickAddCase) throws { try check(item) }

    // MARK: Other moments and zones

    @Test func nearTheEndOfTheYear() {
        let now = "20261230T230000"
        #expect(describe(parse("Tea tomorrow", now: now)?.time) == "2026-12-31")
        #expect(describe(parse("Чай послезавтра в 10", now: now)?.time) == "2027-01-01 10:00-11:00")
        #expect(describe(parse("Tea Dec 29", now: now)?.time) == "2027-12-29")
        #expect(describe(parse("Чай в пятницу", now: now)?.time) == "2027-01-01")
        #expect(describe(parse("Tea at 9pm", now: "20261231T220000")?.time) == "2027-01-01 21:00-22:00")
        #expect(describe(parse("Tea", now: "20261231T233000")?.time) == "2027-01-01 00:00-01:00")
        // The range began last year.
        #expect(describe(parse("Отпуск 30 декабря – 5 января", now: "20270102T100000")?.time) == "2026-12-30..2027-01-05")
    }

    @Test func aroundAClockChange() throws {
        // Clocks in Berlin go forward on 28 March 2027 at 2:00.
        let now = "20270327T120000"
        #expect(describe(parse("Tea tomorrow at 10am", now: now)?.time) == "2027-03-28 10:00-11:00")
        #expect(describe(parse("Tea in 2 days at 10am", now: now)?.time) == "2027-03-29 10:00-11:00")
        #expect(describe(parse("Tea tomorrow 02:30", now: now)?.time) == "2027-03-28 03:30-04:30")
        let night = try #require(parse("Смена с 23:00 до 06:00", now: now)?.time.interval(in: Self.berlin))
        #expect(night.duration == 6 * 3600)
        let swallowed = try #require(parse("Tea tomorrow 02:00-03:00", now: now)?.time.interval(in: Self.berlin))
        #expect(swallowed.duration == 3600)
    }

    @Test func theDayIsTheOneInTheCalendarsZone() throws {
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        // Already the 17th in UTC.
        let result = try #require(parse("Tea tomorrow at 9am", now: "20261216T220000", zone: newYork))
        #expect(describe(result.time, zone: newYork) == "2026-12-17 09:00-10:00")
        #expect(result.time.key == .instant(ICalDate.instant("20261217T140000Z", zone: .gmt)!))
        // The next full hour where hours do not begin together with those of UTC.
        let kolkata = try #require(TimeZone(identifier: "Asia/Kolkata"))
        #expect(describe(parse("Tea", now: "20261216T101000", zone: kolkata)?.time, zone: kolkata) == "2026-12-16 11:00-12:00")
    }

    @Test func theFirstWeekdayDecidesWhatNextWeekIs() {
        // Asked on Wednesday: the coming Sunday belongs to this week or already begins the next one.
        #expect(describe(parse("Tea next sunday", firstWeekday: 2)?.time) == "2026-12-27")
        #expect(describe(parse("Tea next sunday", firstWeekday: 1)?.time) == "2026-12-20")
        #expect(parse("Gym every 2 weeks on sun and mon", firstWeekday: 1)?.recurrence == ["RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU;WKST=SU"])
        #expect(parse("Gym every 2 weeks on sun and mon", firstWeekday: 2)?.recurrence == ["RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU"])
    }

    // MARK: The rest of the result

    @Test func blankTextIsNothing() {
        #expect(parse("") == nil)
        #expect(parse(" \n\t ") == nil)
    }

    @Test func theDefaultDurationIsUsed() {
        #expect(describe(parse("Tea at 1pm", duration: 1800)?.time) == "2026-12-16 13:00-13:30")
        #expect(describe(parse("Tea", duration: 1800)?.time) == "2026-12-16 11:00-11:30")
        #expect(describe(parse("Tea", duration: -5)?.time) == "2026-12-16 11:00-11:00")
    }

    @Test func recognizedRangesCoverThePhrases() throws {
        let text = "Обед с Аней завтра в 13, на 2 часа @ Кафе"
        let result = try #require(parse(text))
        #expect(result.recognized.map { String(text[$0]) } == ["завтра", "в 13", "на 2 часа", "@ Кафе"])
        // The place is found last, but the ranges keep the order of the text.
        let english = "Lunch @ Cafe on friday at 1pm"
        #expect(parse(english)?.recognized.map { String(english[$0]) } == ["@ Cafe", "on friday", "at 1pm"])
        #expect(parse("Mayfair walk")?.recognized == [])
    }

    @Test(arguments: [
        ("Tea", false, false), ("Tea tomorrow", true, false), ("Чай в 13", false, true), ("Чай завтра утром", true, true),
        ("Tea every monday", false, false), ("Tea in 2 hours", true, true), ("Tea tonight", true, true),
    ])
    func flags(_ text: String, hasDate: Bool, hasTime: Bool) {
        #expect(parse(text)?.hasExplicitDate == hasDate)
        #expect(parse(text)?.hasExplicitTime == hasTime)
    }

    @Test func rulesAreOnesTheAppCanExpand() throws {
        for text in ["Tea every day", "Чай по будням", "Tea every 2 weeks on mon and sun", "Чай каждый месяц", "Tea yearly"] {
            let line = try #require(parse(text, firstWeekday: 1)?.recurrence.first)
            #expect(RecurrenceRule(parsing: line) != nil, "\(line)")
        }
    }

    @Test func oddTextNeverCrashes() {
        let odd = [
            "🎉", "👩‍👩‍👧 завтра 🎂 в 7️⃣", "1", "0", "00:00", "24:00", "99:99", "7", "123456789012345678901234567890",
            "at", "в", "@", "@ @ @", "- - -", "...", ":", "at at at at", "from to", "с до", "every", "каждые 0 дней", "every 99 years",
            "in 999 years", "for 999 weeks", "0 Jan", "Jan 0", "Jan 99", "00.00", "31.02", "99.99.9999", "0000-00-00", "9999-12-31",
            "Jan 5-", "Jan 7-5", "5-5 января", "2pm-2pm", "from monday to monday", "29 Feb 2027", "½ pm", "١٢ pm", "e\u{301}\u{301}", "\u{0}\u{200d}",
            "tomorrow" + String(repeating: ".", count: 50_000), String(repeating: "- ", count: 20_000), String(repeating: "7", count: 50_000),
            String(repeating: "Обед с Аней завтра в 13 @ ", count: 2_000), String(repeating: "a", count: 100_000),
        ]
        for text in odd { checkIsSane(text) }

        // Phrases cut and glued together at random; the generator is seeded, so a failure repeats.
        let pieces = ["tomorrow", "завтра", " ", " ", " ", "-", "–", ":", ".", ",", "@", "(", ")", "'", "at", "в", "from", "с", "to", "до", "по",
                      "5", "13", "30", "2027", "05", "pm", "a.m.", "утра", "дня", "jan", "января", "mon", "пятницу", "every", "каждый", "for",
                      "на", "час", "week", "in", "через", "next", "and", "и", "Roma", "🎉", "all", "day", "night", "tonight", "midnight"]
        var state: UInt64 = 42
        for _ in 0..<4_000 {
            var text = ""
            for _ in 0..<12 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                text += pieces[Int(state >> 33) % pieces.count]
            }
            checkIsSane(text)
        }
    }

    private func checkIsSane(_ text: String) {
        guard let result = parse(text) else {
            let isBlank = text.allSatisfy(\.isWhitespace)
            #expect(isBlank)
            return
        }
        switch result.time {
        case let .allDay(start, end): #expect(start < end, "\(text.prefix(80))")
        case let .timed(start, end, _): #expect(start < end, "\(text.prefix(80))")
        }
        for (range, next) in zip(result.recognized, result.recognized.dropFirst()) {
            #expect(range.upperBound <= next.lowerBound, "\(text.prefix(80))")
        }
        let isInside = result.recognized.allSatisfy { !$0.isEmpty && $0.upperBound <= text.endIndex }
        #expect(isInside)
    }
}
