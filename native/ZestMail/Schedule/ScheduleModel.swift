import Foundation
import Observation
import ZestCore
import ZestStore

/// Lists that are not mailboxes: they exist only on this Mac.
enum SchedulePlace: Hashable {
    /// Messages that wait for their time.
    case scheduled
    /// Sent messages that wait for a reply.
    case reminders

    var title: String { self == .scheduled ? "Scheduled" : "Reminders" }
    var systemImage: String { self == .scheduled ? "paperplane.circle" : "bell" }
}

/// What the mailbox has planned: snoozed conversations, reminders, scheduled messages, and what has come back. From the
/// database, by observation.
@Observable @MainActor
final class ScheduleModel {
    private(set) var items: [ScheduledItem] = []
    private(set) var returned: [ReturnedConversation] = []

    /// The returned conversations have changed.
    @ObservationIgnored var onReturned: ([ReturnedConversation]) -> Void = { _ in }
    /// The scheduled messages that need the user's decision have changed.
    @ObservationIgnored var onLate: ([ScheduledItem]) -> Void = { _ in }

    private let store: Store
    private let account: AccountID
    private var tasks: [Task<Void, Never>] = []

    init(store: Store, account: AccountID) {
        self.store = store
        self.account = account
    }

    func start() {
        guard tasks.isEmpty else { return }
        let schedule = store.schedule(of: account), back = store.returned(of: account)
        if let items = try? schedule.fetchNow() { apply(items) }
        if let returned = try? back.fetchNow() { apply(returned) }
        tasks = [
            Task { [weak self] in
                do {
                    for try await items in schedule.values {
                        guard let self, !Task.isCancelled else { return }
                        apply(items)
                    }
                } catch {}
            },
            Task { [weak self] in
                do {
                    for try await returned in back.values {
                        guard let self, !Task.isCancelled else { return }
                        apply(returned)
                    }
                } catch {}
            },
        ]
    }

    func cancel() {
        for task in tasks { task.cancel() }
        tasks = []
    }

    private func apply(_ new: [ScheduledItem]) {
        guard new != items else { return }
        let late = lateSends.map(\.id)
        items = new
        if lateSends.map(\.id) != late { onLate(lateSends) }
    }

    private func apply(_ new: [ReturnedConversation]) {
        guard new != returned else { return }
        returned = new
        onReturned(new)
    }

    /// Those that wait for their time and those that ask, the nearest first.
    var sends: [ScheduledItem] { items.filter { $0.kind == .send } }
    var lateSends: [ScheduledItem] { items.filter { $0.kind == .send && $0.state == .late } }
    var reminders: [ScheduledItem] { items.filter { $0.kind == .reminder && $0.state == .waiting } }
    func items(in place: SchedulePlace) -> [ScheduledItem] { place == .scheduled ? sends : reminders }

    func isScheduled(_ draft: DraftID) -> Bool { items.contains { $0.draft == draft } }

    /// What waits for its time in the conversation of the message.
    func waiting(_ kind: ScheduledItem.Kind, for row: MessageRow) -> ScheduledItem? {
        items.first { $0.kind == kind && $0.state == .waiting && isAbout($0, row) }
    }

    func returnedItem(for row: MessageRow) -> ScheduledItem? { returned.first { isAbout($0.item, row) }?.item }

    /// The conversation is in the inbox only because of a reminder: its messages are not really there.
    func isOnlyReminder(_ row: MessageRow) -> Bool {
        guard let conversation = returned.first(where: { isAbout($0.item, row) }), conversation.item.kind == .reminder else { return false }
        return conversation.rows.count == 1 && conversation.rows[0].id == conversation.item.message
    }

    private func isAbout(_ item: ScheduledItem, _ row: MessageRow) -> Bool {
        item.message == row.id || (item.thread != nil && item.thread == row.threadID)
    }

    /// For the end of the row: when the conversation returns, or why it is back.
    /// - Parameter isInbox: the list is the inbox: a returned conversation says so only there.
    func note(for row: MessageRow, isInbox: Bool) -> String? {
        if isInbox {
            return returnedItem(for: row).map {
                switch $0.reason {
                case .reply: "New reply"
                case .noReply: "No reply"
                case .due, nil: "Back from snooze"
                }
            }
        }
        if let snooze = waiting(.snooze, for: row) { return "Until \(MailFormat.laterDate(snooze.due))" }
        return waiting(.reminder, for: row).map { "Reminder \(MailFormat.laterDate($0.due))" }
    }
}

extension MailFormat {
    /// A moment in the future, short: "18:00", "Tomorrow 08:00", "Fri 08:00", "4 Jan 08:00".
    static func laterDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if days == 1 { return "Tomorrow \(time)" }
        if days == -1 { return "Yesterday \(time)" }
        if days > 1, days < 7 { return "\(date.formatted(.dateTime.weekday(.abbreviated))) \(time)" }
        let isThisYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        return isThisYear || (days > 0 && days < 180) ? "\(date.formatted(.dateTime.day().month(.abbreviated))) \(time)"
            : date.formatted(date: .numeric, time: .shortened)
    }
}
