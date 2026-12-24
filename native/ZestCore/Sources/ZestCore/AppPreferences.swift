import Foundation

/// The user's settings of the app and its mail, the same for all mailboxes. A value: read it with `init(from:)`, change it,
/// `save(to:)`. The calendar has its own, see `CalendarPreferences`.
public struct AppPreferences: Hashable, Sendable, Codable {
    public enum Appearance: String, Sendable, Codable, CaseIterable {
        /// As in System Settings.
        case system
        case light, dark
    }

    /// When an opened message becomes read.
    public enum MarkAsRead: String, Sendable, Codable, CaseIterable {
        case opened
        /// After `markAsReadDelay`.
        case delayed
        /// Only by the user.
        case manually
    }

    /// What is opened when the open message leaves the list.
    public enum AfterRemoval: String, Sendable, Codable, CaseIterable {
        /// The message below, or the one above if it was the last.
        case next
        /// The message above, or the one below if it was the first.
        case previous
        case nothing
    }

    public enum ListDensity: String, Sendable, Codable, CaseIterable {
        case comfortable
        /// Without the beginning of the text.
        case compact
    }

    public enum Reply: String, Sendable, Codable, CaseIterable { case sender, everyone }

    public static let markAsReadDelay: Duration = .seconds(3)
    /// In seconds.
    public static let undoSendDelays = [5, 10, 20, 30]
    public static let defaultUndoSendDelay = 10

    public var appearance: Appearance
    /// Notifications about new mail, in all mailboxes.
    public var mailNotifications: Bool
    /// Of new mail, only what Smart Inbox puts in Important.
    public var importantNotificationsOnly: Bool
    /// The number of unread messages on the Dock icon.
    public var dockBadge: Bool
    /// Remote images are shown without asking, except in Junk.
    public var showsRemoteImages: Bool
    public var markAsRead: MarkAsRead
    public var afterRemoval: AfterRemoval
    public var listDensity: ListDensity
    /// How long a sent message can be taken back, in seconds. One of `undoSendDelays`.
    public var undoSendDelay: Int
    /// What the R key does; A does the other.
    public var replyKey: Reply
    /// The signature goes into replies and forwards too, not only into new messages.
    public var signsReplies: Bool
    /// Sending a reply also archives the conversation, unless the user chooses the other button.
    public var sendsAndArchives: Bool
    /// The hour of "Tomorrow", "Next week" and any day named without an hour.
    public var morningHour: Int
    /// The day of "This weekend": 7 is Saturday, 1 is Sunday, as in `Calendar`.
    public var weekendDay: Int
    /// In how many days to remind of a message without a reply, unless the user says otherwise. One of `reminderPeriods`.
    public var reminderDays: Int
    /// A scheduled message that is later than this, in minutes, asks before it goes out. One of `lateSendLimits`; 0: never asks.
    public var lateSendLimit: Int

    public static let morningHours = Array(5...12)
    public static let reminderPeriods = [1, 3, 7]
    public static let lateSendLimits = [15, 60, 240, 1440, 0]

    public init(appearance: Appearance = .system, mailNotifications: Bool = true, importantNotificationsOnly: Bool = false,
                dockBadge: Bool = true, showsRemoteImages: Bool = false, markAsRead: MarkAsRead = .opened,
                afterRemoval: AfterRemoval = .next, listDensity: ListDensity = .comfortable,
                undoSendDelay: Int = AppPreferences.defaultUndoSendDelay, replyKey: Reply = .sender, signsReplies: Bool = true,
                sendsAndArchives: Bool = false, morningHour: Int = LaterTimes.defaultMorningHour, weekendDay: Int = 7,
                reminderDays: Int = 3, lateSendLimit: Int = 60) {
        self.appearance = appearance; self.mailNotifications = mailNotifications
        self.importantNotificationsOnly = importantNotificationsOnly; self.dockBadge = dockBadge
        self.showsRemoteImages = showsRemoteImages; self.markAsRead = markAsRead; self.afterRemoval = afterRemoval
        self.listDensity = listDensity; self.undoSendDelay = undoSendDelay; self.replyKey = replyKey; self.signsReplies = signsReplies
        self.sendsAndArchives = sendsAndArchives; self.morningHour = morningHour; self.weekendDay = weekendDay
        self.reminderDays = reminderDays; self.lateSendLimit = lateSendLimit
    }

    /// A setting that is missing or unreadable (another version of the app wrote it) gets its default, the others stay.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self), standard = Self()
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { ((try? values.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback }
        func choice(_ key: CodingKeys, of choices: [Int], _ fallback: Int) -> Int {
            let value = read(key, fallback)
            return choices.contains(value) ? value : fallback
        }
        let delay = read(.undoSendDelay, standard.undoSendDelay)
        self.init(appearance: read(.appearance, standard.appearance),
                  mailNotifications: read(.mailNotifications, standard.mailNotifications),
                  importantNotificationsOnly: read(.importantNotificationsOnly, standard.importantNotificationsOnly),
                  dockBadge: read(.dockBadge, standard.dockBadge),
                  showsRemoteImages: read(.showsRemoteImages, standard.showsRemoteImages),
                  markAsRead: read(.markAsRead, standard.markAsRead),
                  afterRemoval: read(.afterRemoval, standard.afterRemoval),
                  listDensity: read(.listDensity, standard.listDensity),
                  undoSendDelay: Self.undoSendDelays.contains(delay) ? delay : standard.undoSendDelay,
                  replyKey: read(.replyKey, standard.replyKey),
                  signsReplies: read(.signsReplies, standard.signsReplies),
                  sendsAndArchives: read(.sendsAndArchives, standard.sendsAndArchives),
                  morningHour: choice(.morningHour, of: Self.morningHours, standard.morningHour),
                  weekendDay: choice(.weekendDay, of: [1, 7], standard.weekendDay),
                  reminderDays: choice(.reminderDays, of: Self.reminderPeriods, standard.reminderDays),
                  lateSendLimit: choice(.lateSendLimit, of: Self.lateSendLimits, standard.lateSendLimit))
    }

    /// `lateSendLimit` in seconds; nil: never asks.
    public var lateSendInterval: TimeInterval? { lateSendLimit == 0 ? nil : TimeInterval(lateSendLimit * 60) }

    // MARK: - Storage

    static let key = "app.preferences"

    /// What was saved, or the defaults.
    public init(from defaults: UserDefaults) {
        self = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

extension AppPreferences.AfterRemoval {
    /// Which item to open instead of the one at `index`, given that `leaving` are about to go.
    public func successor<ID: Hashable>(of index: Int, in order: [ID], leaving: Set<ID>) -> ID? {
        func below() -> ID? { order[(index + 1)...].first { !leaving.contains($0) } }
        func above() -> ID? { order[..<index].last { !leaving.contains($0) } }
        return switch self {
        case .next: below() ?? above()
        case .previous: above() ?? below()
        case .nothing: nil
        }
    }
}
