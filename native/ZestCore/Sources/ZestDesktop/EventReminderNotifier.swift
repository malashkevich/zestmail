import Foundation
import ZestCore
import ZestStore

/// Reminds of events: one for the whole app, unlike `MailNotifier`. Watches the calendars of its accounts in the database,
/// wakes up when a reminder is due (see `EventReminderPlanner` for the rule) and takes a reminder back once its event is
/// deleted, cancelled, moved, declined or over for a day. Calendars that are not shown on the grid do not remind.
///
/// Life cycle: `init` → `setAccounts(_:)`, `start()` → … → `stop()`. What has been shown is remembered between launches.
@MainActor
public final class EventReminderNotifier {
    private let store: Store
    private let center: any NotificationCenterClient
    private let settings: UserDefaults
    private let calendar: @Sendable () -> Calendar
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    /// Follows `CalendarPreferences.remindersEnabled`. While it is off nothing new is shown; turned on again, it shows
    /// what the rule for missed reminders allows.
    public var isEnabled: Bool { didSet { if isEnabled != oldValue { look() } } }
    public private(set) var accounts: Set<AccountID> = []

    private var worker: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var signal: AsyncStream<Void>.Continuation?
    /// Events around the present, of every account. nil: not read yet.
    private var occurrences: [EventOccurrence]?
    private var watchedSince: Date?
    private var watchedZone: TimeZone?
    /// The keys of the reminders that have been shown and the starts of their events.
    private var shown: [String: Date]

    static let shownKey = "calendar.shownReminders"
    private static let day: TimeInterval = 86_400
    /// Looks at the clock at least this often: the user can set it, or fly to another time zone.
    private static let longestSleep: TimeInterval = 15 * 60
    /// How long one span of days is watched before it moves on.
    private static let watchLength: TimeInterval = day / 4

    /// - Parameters:
    ///   - settings: where to remember what has been shown.
    ///   - calendar: for the time zone and the texts.
    ///   - sleep: waits for so many seconds; tests replace it together with `now`.
    public init(store: Store, center: any NotificationCenterClient, settings: UserDefaults, isEnabled: Bool = true,
                calendar: @escaping @Sendable () -> Calendar = { .current }, now: @escaping @Sendable () -> Date = Date.init,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.store = store
        self.center = center
        self.settings = settings
        self.isEnabled = isEnabled
        self.calendar = calendar
        self.now = now
        self.sleep = sleep
        shown = (settings.dictionary(forKey: Self.shownKey) as? [String: Double] ?? [:]).mapValues(Date.init(timeIntervalSince1970:))
    }

    /// Whose events to remind of. Can change at any time. Reminders already shown for an account that is left out stay:
    /// see `removeAll(of:)`.
    public func setAccounts(_ accounts: Set<AccountID>) {
        guard accounts != self.accounts else { return }
        self.accounts = accounts
        look()
    }

    public func start() {
        guard worker == nil else { return }
        let (signals, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        signal = continuation
        // One at a time: two passes at once would show the same reminder twice.
        worker = Task { [weak self, center] in
            await center.requestPermission()
            for await _ in signals {
                guard let self, !Task.isCancelled else { return }
                await self.pass()
            }
        }
        watch()
    }

    /// Stops the work. What has been shown stays: it can still be clicked after the next launch.
    public func stop() {
        for task in [worker, watcher, timer] { task?.cancel() }
        worker = nil; watcher = nil; timer = nil
        signal?.finish(); signal = nil
        occurrences = nil
    }

    /// Checks now what is due. Not needed in the ordinary course of things; for when the Mac wakes up.
    public func look() { signal?.yield() }

    /// The account is being disconnected: takes back its reminders. Call after it has left `setAccounts(_:)`.
    public func removeAll(of account: AccountID) async {
        await remove { target, _ in target == account }
    }

    // MARK: - Work

    private func watch() {
        watcher?.cancel()
        let since = now()
        let zone = calendar().timeZone
        watchedSince = since
        watchedZone = zone
        // Back for the events that have started, ahead for the earliest reminder there can be.
        let window = DateInterval(start: since - Self.day, end: since + TimeInterval(EventReminders.maxMinutes * 60) + Self.watchLength + Self.day)
        let query = store.occurrences(in: window, zone: zone)
        watcher = Task { [weak self] in
            do {
                for try await found in query.values {
                    guard let self, !Task.isCancelled else { return }
                    self.occurrences = found
                    self.look()
                }
            } catch {}
        }
    }

    private func pass() async {
        let moment = now()
        if let watchedSince, abs(moment.timeIntervalSince(watchedSince)) > Self.watchLength || watchedZone != calendar().timeZone { watch() }
        guard let occurrences else { return }
        let own = occurrences.filter { accounts.contains($0.account) && EventReminderPlanner.canRemind(of: $0) }
        var next: Date?
        if isEnabled {
            let plan = EventReminderPlanner.plan(for: own, now: moment, shown: Set(shown.keys.map(EventReminderKey.init(rawValue:))))
            next = plan.next
            for reminder in plan.due {
                // First remember, then show: once too few is better than again at every launch.
                remember(reminder, now: moment)
                await center.post(.reminder(of: reminder.occurrence, now: moment, calendar: calendar()))
                guard !Task.isCancelled else { return }
            }
        }
        let current = Set(own.map(\.id)), accounts = accounts
        await remove { accounts.contains($0) && !current.contains($1) }
        guard !Task.isCancelled else { return }
        wait(until: next)
    }

    private func wait(until next: Date?) {
        timer?.cancel()
        let pause = min(max(next?.timeIntervalSince(now()) ?? .infinity, 0.05), Self.longestSleep)
        timer = Task { [weak self, sleep] in
            do { try await sleep(pause) } catch { return }
            guard !Task.isCancelled else { return }
            self?.look()
        }
    }

    private func remember(_ reminder: DueEventReminder, now: Date) {
        for key in reminder.keys { shown[key.rawValue] = reminder.occurrence.start }
        // A reminder of an event that started long ago cannot become due again.
        shown = shown.filter { $0.value > now - 2 * Self.day }
        settings.set(shown.mapValues(\.timeIntervalSince1970), forKey: Self.shownKey)
    }

    private func remove(where condition: (AccountID, EventOccurrence.ID) -> Bool) async {
        let stale = await center.delivered().filter { identifier in
            guard case let .event(account, occurrence)? = NotificationTarget(identifier: identifier) else { return false }
            return condition(account, occurrence)
        }
        if !stale.isEmpty, !Task.isCancelled { center.remove(stale) }
    }
}
