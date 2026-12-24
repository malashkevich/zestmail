import Foundation
import Observation
import ZestCore
import ZestStore

/// The invitation in an open message, next to what the calendar knows about it. Every open message of a conversation has
/// its own.
@Observable @MainActor
final class InvitationModel {
    /// The question to the server about an event the calendar does not have.
    enum Lookup {
        case notNeeded, running
        /// The server does not have the event either.
        case missing
        case failed
    }

    /// nil: the message carries no invitation, or its body is not loaded yet.
    private(set) var invitation: MessageInvitation?
    private(set) var lookup = Lookup.notNeeded

    /// nil: this mailbox knows nothing about calendars.
    let link: CalendarLink?
    private let store: Store
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    /// The server is asked once per opened message.
    @ObservationIgnored private var hasAsked = false

    init(store: Store, link: CalendarLink?) {
        self.store = store
        self.link = link
    }

    func show(_ id: MessageID?) {
        cancel()
        lookup = .notNeeded
        hasAsked = false
        guard let id else { return invitation = nil }
        let query = store.invitation(of: id)
        // Read at once: a card that comes after the text would push it down.
        receive((try? query.fetchNow()) ?? nil, of: id)
        observation = Task { [weak self] in
            // After an error the card stays as it is: the reader reports the database itself.
            do {
                for try await found in query.values {
                    guard let self, !Task.isCancelled else { return }
                    self.receive(found, of: id)
                }
            } catch {}
        }
    }

    func cancel() {
        observation?.cancel(); observation = nil
        lookupTask?.cancel(); lookupTask = nil
        if lookup == .running { lookup = .notNeeded }
    }

    private func receive(_ new: MessageInvitation?, of id: MessageID) {
        if new != invitation { invitation = new }
        guard let new, new.method != .cancel, new.standing == .notInCalendar || new.standing == .calendarIsBehind,
              !hasAsked, let link, link.hasCalendar else { return }
        hasAsked = true
        lookup = .running
        lookupTask = Task { [weak self] in
            // Going through the list with the arrow keys must not send a request for every message.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let outcome: Lookup
            do { outcome = try await link.fetchEvent(of: id) ? .notNeeded : .missing } catch { outcome = .failed }
            if !Task.isCancelled { self?.lookup = outcome }
        }
    }

    // MARK: - Answering

    /// What the card says and offers.
    enum State: Equatable {
        case canAnswer
        /// The owner's own event.
        case organizer
        case cancelled
        /// A newer version of the event is in the calendar, and a newer message about it in the mailbox.
        case outdated
        /// The message is a guest's answer to the owner's event.
        case answered
        case proposedTime
        case lookingUp
        case notInCalendar
        case lookupFailed
        /// The calendar of an account that has none.
        case noCalendar
        case readOnlyCalendar
        /// Neither an invitation nor an answer: just about the event.
        case information
        /// The event is here, but the owner is not on the list: the invitation may have come through a group.
        case notGuest
    }

    /// - Parameter isOwn: the address belongs to the owner of the mailbox.
    func state(isOwn: (EmailAddress) -> Bool) -> State? {
        guard let invitation else { return nil }
        switch invitation.method {
        case .reply: return .answered
        case .counter: return .proposedTime
        case .cancel: return invitation.standing == .outdated ? .outdated : .cancelled
        case .request, .publish, .other: break
        }
        switch invitation.standing {
        case .cancelled: return .cancelled
        case .outdated: return .outdated
        case .current, .calendarIsBehind, .notInCalendar: break
        }
        if invitation.method == .other { return .information }
        if invitation.event.organizer.map(isOwn) == true { return .organizer }
        if lookup == .running { return .lookingUp }
        if invitation.canAnswer { return .canAnswer }
        if invitation.standing == .notInCalendar || invitation.occurrence == nil {
            guard link?.hasCalendar == true else { return .noCalendar }
            return lookup == .failed ? .lookupFailed : .notInCalendar
        }
        return invitation.calendar?.canEdit == false ? .readOnlyCalendar : .notGuest
    }

    /// An invitation to a series is answered as a whole, one to a single occurrence for that occurrence.
    func respond(_ response: AttendeeResponse) {
        guard let link, let invitation, let occurrence = invitation.occurrence else { return }
        let isWhole = invitation.event.originalStart == nil
        Task { await link.respond(to: occurrence, response, wholeSeries: isWhole) }
    }

    func showInCalendar() {
        if let occurrence = invitation?.occurrence { link?.show(occurrence) }
    }
}
