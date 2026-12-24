import Foundation
import Observation
import ZestCore
import ZestEngine
import ZestStore

/// When the guests of the event in the editor are busy, and when everyone would be free.
///
/// The provider is asked about the day of the event and the week after it at once, so that a better time can be offered
/// without another question. The answers are kept while the editor is open.
@Observable @MainActor
final class GuestTimesModel {
    enum State { case checking, free, busy, unknown }

    struct Guest: Identifiable {
        /// The address in lowercase.
        var id: String
        var name: String
        var state: State
        /// During the days that were asked about.
        var busy: [DateInterval]
    }

    /// What has to be known for the present content of the editor.
    struct Request: Equatable {
        var account: AccountID
        /// In lowercase, in the order of the guests.
        var addresses: [String]
        /// Starts of days.
        var days: [Date]
    }

    /// By address, then by the start of the day.
    private var known: [String: [Date: GuestAvailability]] = [:]
    /// When the owner is busy during the days of the last request.
    private var own: [DateInterval] = []
    /// Why nothing new is known, a text for display.
    private(set) var problem: String?
    /// The account has no access to its calendar: there is a bar about that already.
    private var isDenied = false

    @ObservationIgnored private let form: EventForm
    @ObservationIgnored private unowned let calendar: CalendarModel
    @ObservationIgnored private var current: Request?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// How many days after the day of the event a better time is looked for.
    private static let horizon = 7
    /// Nobody compares the plans of guests for longer than that.
    private static let longest = 31
    private static let typingDelay = Duration.milliseconds(300)
    private static let retryDelay = Duration.seconds(20)
    /// The owner among the guests; no address looks like this.
    private static let owner = ""

    init(form: EventForm, calendar: CalendarModel) {
        self.form = form
        self.calendar = calendar
    }

    // MARK: - The question

    /// nil: there is nothing to ask about, or nobody to ask.
    var request: Request? {
        guard !form.isAllDay, form.end >= form.start, let info = calendar.calendar(form.calendar), calendar.engine(of: info.account) != nil else { return nil }
        let addresses = people.map(\.id)
        guard !addresses.isEmpty else { return nil }
        let system = calendar.calendar, first = system.startOfDay(for: form.start)
        let length = system.dateComponents([.day], from: first, to: form.end).day ?? 0
        guard length <= Self.longest else { return nil }
        let days = (0...max(Self.horizon, length)).compactMap { system.date(byAdding: .day, value: $0, to: first) }
        return Request(account: info.account, addresses: addresses, days: days)
    }

    /// Whoever can be asked about: not the owner, whose events are here, and not an address that is still being typed.
    private var people: [(id: String, name: String)] {
        let owner = calendar.calendar(form.calendar)?.accountEmail.lowercased()
        var seen: Set<String> = []
        return form.guests.compactMap { guest in
            let id = guest.email.lowercased()
            return guest.isValid && id != owner && seen.insert(id).inserted ? (id, guest.displayName) : nil
        }
    }

    /// The editor shows something else now.
    func update() {
        let request = request
        guard request != current else { return }
        let isFirst = current == nil
        if request?.account != current?.account { (known, isDenied) = ([:], false) }
        current = request
        task?.cancel()
        problem = nil
        guard let request else { return }
        task = Task { [weak self] in
            if !isFirst { try? await Task.sleep(for: Self.typingDelay) }
            // A failure may pass while the editor is open.
            while !Task.isCancelled, await self?.load(request) == false { try? await Task.sleep(for: Self.retryDelay) }
        }
    }

    func stop() { task?.cancel() }

    /// - Returns: false if it makes sense to try again later.
    private func load(_ request: Request) async -> Bool {
        guard let first = request.days.first, let last = request.days.last, let engine = calendar.engine(of: request.account) else { return true }
        let end = nextDay(last)
        let edited = form.occurrence?.id
        let events = (try? await calendar.store.occurrences(in: DateInterval(start: first, end: end), zone: calendar.zone).fetch()) ?? []
        guard !Task.isCancelled else { return true }
        own = events.filter { !$0.isTransparent && $0.myResponse != .declined && $0.status != .cancelled && $0.id != edited }
            .map { DateInterval(start: $0.start, end: $0.end) }

        let missing = request.addresses.filter { address in request.days.contains { known[address]?[$0] == nil } }
        // The days follow one another, so one question covers all that is missing.
        let days = request.days.filter { day in missing.contains { known[$0]?[day] == nil } }
        guard let from = days.first, let to = days.last.map(nextDay) else {
            problem = nil
            return true
        }
        do {
            let found = try await engine.busyTimes(of: missing, in: DateInterval(start: from, end: to))
            guard !Task.isCancelled else { return true }
            for (address, availability) in found {
                for day in days {
                    let span = DateInterval(start: day, end: nextDay(day))
                    known[address.lowercased(), default: [:]][day] = switch availability {
                    case .unknown: .unknown
                    case let .busy(times): .busy(times.compactMap { $0.intersection(with: span) }.filter { $0.duration > 0 })
                    }
                }
            }
            problem = nil
            return true
        } catch {
            guard !Task.isCancelled, let trouble = CalendarStatus.Problem(error) else { return true }
            switch trouble {
            case .accessNeeded:
                isDenied = true
                return true
            case .offline:
                problem = "Can’t check availability offline"
                return false
            case .signInNeeded:
                problem = "Sign in to this account again to check availability"
                return true
            case let .unavailable(reason):
                problem = reason
                return true
            case let .failed(reason):
                problem = reason
                return false
            }
        }
    }

    private func nextDay(_ day: Date) -> Date { calendar.calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400) }

    // MARK: - The answer

    var isShown: Bool { !isDenied && request != nil }

    var slot: DateInterval { DateInterval(start: form.start, end: max(form.start, form.end)) }

    var guests: [Guest] {
        let slot = slot, days = days(of: slot)
        return people.map { person in
            let answers = days.map { known[person.id]?[$0] }
            let busy = busy(person.id)
            let state: State = if answers.contains(nil) { .checking } else if answers.contains(.unknown) { .unknown }
                else { MeetingTimeFinder(availability: [person.id: .busy(busy)]).isFree(slot) ? .free : .busy }
            return Guest(id: person.id, name: person.name, state: state, busy: busy)
        }
    }

    private func days(of slot: DateInterval) -> [Date] {
        let system = calendar.calendar
        var days = [system.startOfDay(for: slot.start)]
        while let last = days.last, nextDay(last) < slot.end, days.count <= Self.longest { days.append(nextDay(last)) }
        return days
    }

    /// Without the event being edited: a guest is busy with that one, but not in the way of it.
    private func busy(_ address: String) -> [DateInterval] {
        let times = (known[address] ?? [:]).values.flatMap { if case let .busy(times) = $0 { times } else { [DateInterval]() } }.sorted()
        guard let event = form.originalSpan, form.attending.contains(address) else { return times }
        return times.flatMap { time in
            guard time.start < event.end, event.start < time.end else { return [time] }
            var rest: [DateInterval] = []
            if time.start < event.start { rest.append(DateInterval(start: time.start, end: event.start)) }
            if event.end < time.end { rest.append(DateInterval(start: event.end, end: time.end)) }
            return rest
        }
    }

    /// Times when everyone is free, the owner too: first on the day of the event, then on the working days after it.
    var suggestions: [DateInterval] {
        guard let current, let first = current.days.first, let last = current.days.last else { return [] }
        let start = max(first, Date()), end = nextDay(last)
        guard start < end else { return [] }
        var availability: [String: GuestAvailability] = [Self.owner: .busy(own)]
        for person in people { availability[person.id] = .busy(busy(person.id)) }
        return MeetingTimeFinder(availability: availability, workingHours: calendar.preferences.workingHours, calendar: calendar.calendar)
            .suggestions(in: DateInterval(start: start, end: end), duration: slot.duration)
    }

    func choose(_ slot: DateInterval) {
        form.start = slot.start
        form.end = slot.end
    }

    static func summary(_ guests: [Guest]) -> String {
        let busy = guests.filter { $0.state == .busy }, unknown = guests.filter { $0.state == .unknown }
        if busy.count == 1 { return "\(busy[0].name) is busy" }
        if busy.count > 1 { return busy.count == guests.count ? "Everyone is busy" : "\(busy.count) guests are busy" }
        if guests.contains(where: { $0.state == .checking }) { return "Checking availability…" }
        if unknown.isEmpty { return guests.count == 1 ? "\(guests[0].name) is free" : "Everyone is free" }
        if unknown.count == guests.count { return "Availability is not shared" }
        return "The others are free"
    }
}
