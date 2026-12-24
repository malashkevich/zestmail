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

    /// - Parameter open: shows the event in the calendar section.
    init(account: AccountID, calendar: CalendarModel, open: @escaping (EventOccurrence) -> Void) {
        self.account = account
        self.calendar = calendar
        self.open = open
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
}
