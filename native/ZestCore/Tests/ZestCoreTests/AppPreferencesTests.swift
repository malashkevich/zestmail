import Foundation
import Testing
@testable import ZestCore

struct AppPreferencesTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "zest-app-preferences-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func defaultsAndARoundTrip() throws {
        try withDefaults { defaults in
            #expect(AppPreferences(from: defaults) == AppPreferences())
            let changed = AppPreferences(appearance: .dark, mailNotifications: false, importantNotificationsOnly: true, dockBadge: false,
                                         showsRemoteImages: true, markAsRead: .manually, afterRemoval: .nothing, listDensity: .compact,
                                         undoSendDelay: 30, replyKey: .everyone, signsReplies: false, morningHour: 10,
                                         weekendDay: 1, reminderDays: 7, lateSendLimit: 0)
            changed.save(to: defaults)
            #expect(AppPreferences(from: defaults) == changed)
        }
    }

    @Test func whatCannotBeReadGetsItsDefault() throws {
        try withDefaults { defaults in
            defaults.set(Data(#"{"appearance":"sepia","undoSendDelay":7,"dockBadge":"no","markAsRead":"manually","morningHour":25,"lateSendLimit":3,"unknown":1}"#.utf8),
                         forKey: AppPreferences.key)
            #expect(AppPreferences(from: defaults) == AppPreferences(markAsRead: .manually))
            defaults.set(Data("nonsense".utf8), forKey: AppPreferences.key)
            #expect(AppPreferences(from: defaults) == AppPreferences())
        }
    }

    @Test func whatOpensAfterRemoval() {
        typealias After = AppPreferences.AfterRemoval
        let order = [1, 2, 3, 4]
        #expect(After.next.successor(of: 1, in: order, leaving: [2, 3]) == 4)
        #expect(After.next.successor(of: 3, in: order, leaving: [4]) == 3)
        #expect(After.previous.successor(of: 2, in: order, leaving: [2, 3]) == 1)
        #expect(After.previous.successor(of: 0, in: order, leaving: [1]) == 2)
        #expect(After.nothing.successor(of: 1, in: order, leaving: [2]) == nil)
        #expect(After.next.successor(of: 0, in: [1], leaving: [1]) == nil)
    }
}
