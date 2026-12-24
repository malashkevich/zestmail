import Foundation
import Testing
@testable import ZestCore

struct CalendarPreferencesTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "zest-preferences-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func defaultsAndARoundTrip() throws {
        try withDefaults { defaults in
            var preferences = CalendarPreferences(from: defaults)
            #expect(preferences == CalendarPreferences())
            #expect(preferences.eventDuration == 60 && preferences.workingHours == WorkingHours(start: 9, end: 18))
            #expect(preferences.remindersEnabled && preferences.firstWeekday == .system && preferences.defaultCalendar == nil)
            preferences.firstWeekday = .saturday
            preferences.defaultCalendar = CalendarReference(accountEmail: " Me@Example.com", calendar: .init("team"))
            preferences.eventDuration = 30
            preferences.workingHours = WorkingHours(start: 8, end: 16)
            preferences.remindersEnabled = false
            preferences.save(to: defaults)
            #expect(CalendarPreferences(from: defaults) == preferences)
            #expect(preferences.defaultCalendar?.accountEmail == "me@example.com")
        }
    }

    @Test func whatCannotBeReadGetsItsDefault() throws {
        try withDefaults { defaults in
            defaults.set(Data(#"{"firstWeekday":"wednesday","eventDuration":-5,"workingHours":{"start":22,"end":4},"remindersEnabled":false}"#.utf8),
                         forKey: CalendarPreferences.key)
            #expect(CalendarPreferences(from: defaults) == CalendarPreferences(workingHours: WorkingHours(start: 22, end: 23), remindersEnabled: false))
            defaults.set(Data("nonsense".utf8), forKey: CalendarPreferences.key)
            #expect(CalendarPreferences(from: defaults) == CalendarPreferences())
        }
    }

    @Test func theFirstDayOfTheWeek() {
        var system = Calendar(identifier: .gregorian)
        system.firstWeekday = 5
        #expect(CalendarPreferences.FirstWeekday.allCases.map { $0.applied(to: system).firstWeekday } == [5, 2, 1, 7])
    }
}
