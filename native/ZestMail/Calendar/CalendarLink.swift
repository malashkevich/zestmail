import Foundation
import ZestCore
import ZestEngine
import ZestStore

/// What the mail of an account needs from its calendar: the event of an invitation, the answer to it, the way to the grid.
@MainActor
final class CalendarLink {
    private let account: AccountID
    private weak var calendar: CalendarModel?
    private let open: (EventOccurrence) -> Void
    private let create: (EventDraft) -> Void

    /// - Parameters:
    ///   - open: shows the event in the calendar section.
    ///   - create: opens the editor there, filled in with the draft.
    init(account: AccountID, calendar: CalendarModel, open: @escaping (EventOccurrence) -> Void, create: @escaping (EventDraft) -> Void) {
        self.account = account
        self.calendar = calendar
        self.open = open
        self.create = create
    }

    /// The account has calendars. Those of an IMAP account are nowhere to be found.
    var hasCalendar: Bool { engine != nil }

    private var engine: CalendarEngine? { calendar?.engine(of: account) }

    /// Asks the server for the event of the invitation in this message.
    /// - Returns: false if it is in none of the calendars.
    func fetchEvent(of message: MessageID) async throws -> Bool {
        guard let engine else { return false }
        return try await engine.fetchInvitedEvent(of: message)
    }

    func respond(to occurrence: EventOccurrence, _ response: AttendeeResponse, wholeSeries: Bool) async {
        await calendar?.editor.respond(to: occurrence, response, wholeSeries: wholeSeries)
    }

    func show(_ occurrence: EventOccurrence) { open(occurrence) }

    /// There is a calendar to put a new event in, not necessarily one of this account.
    var canCreateEvent: Bool { calendar?.editor.canCreate == true }

    /// Offers to make an event about a message, with the people in it as guests. The user sets the time and saves it.
    /// - Parameter own: the addresses of the owner of the mailbox.
    func createEvent(about header: ReaderModel.Header, own: [String]) {
        guard let calendar else { return }
        let start = calendar.preferences.workingHours.nextStart(after: Date(), in: calendar.calendar)
        create(EventDraft(subject: header.row.subject, from: header.row.from, to: header.row.to, cc: header.cc, own: own,
                          time: .timed(start: start, end: start.addingTimeInterval(calendar.editor.defaultLength), timeZone: calendar.zone.identifier)))
    }
}
