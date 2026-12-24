import SwiftUI
import ZestCore
import ZestStore

/// The invitation above the text of a message: what, when, where, who, and the answer.
struct InvitationCard: View {
    let model: InvitationModel
    let invitation: MessageInvitation
    let state: InvitationModel.State
    /// The keys answer the open message only, so only its card names them.
    let hasKeys: Bool

    private var event: RemoteEvent { invitation.event }
    private var isCancelled: Bool { state == .cancelled }
    /// A cancelled event may still be in a calendar that has not caught up, but not for long.
    private var canShow: Bool { invitation.occurrence != nil && !isCancelled }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            dateTile
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if let headline { status(headline.text, headline.systemImage, headline.tint) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(event.title.isEmpty ? "(No title)" : event.title)
                        .font(Theme.Font.conversationTitle)
                        .strikethrough(isCancelled)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Text((state == .proposedTime ? "Proposed: " : "") + EventText.when(event.time))
                        .strikethrough(isCancelled)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if state == .proposedTime, let occurrence = invitation.occurrence, occurrence.time != event.time {
                        Text("Now: \(EventText.when(occurrence.time))").foregroundStyle(Theme.Palette.textSecondary)
                    }
                    if let repeats = EventCard.repeats(event.recurrence) {
                        Label(repeats, systemImage: "repeat")
                            .labelStyle(.titleAndIcon)
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    if let location = event.location { row("mappin.and.ellipse") { Text(location).textSelection(.enabled) } }
                    if let people { row("person.2") { Text(people) } }
                    if let calendar = invitation.calendar {
                        HStack(spacing: Theme.Space.s) {
                            RoundedRectangle(cornerRadius: 3).fill(CalendarModel.color(of: calendar)).frame(width: 10, height: 10).frame(width: 14)
                            Text(EventText.name(calendar)).lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Calendar: \(EventText.name(calendar))")
                    }
                }
                .foregroundStyle(Theme.Palette.textSecondary)
                if state == .lookingUp {
                    HStack(spacing: Theme.Space.s) {
                        ProgressView().controlSize(.mini).frame(width: 14)
                        Text("Checking your calendar…").foregroundStyle(Theme.Palette.textTertiary)
                    }
                    .frame(height: 24)
                }
                if let note { footnote(note) }
                if state == .canAnswer || canShow { buttons }
            }
        }
        .font(Theme.Font.small)
        .foregroundStyle(Theme.Palette.textPrimary)
        .padding(Theme.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.sectionBar))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Invitation")
    }

    private var dateTile: some View {
        let start = event.time.interval(in: .current).start
        return VStack(spacing: 0) {
            Text(start.formatted(.dateTime.month(.abbreviated)))
                .font(Theme.Font.caption)
                .foregroundStyle(isCancelled ? Theme.Palette.textTertiary : Theme.Palette.accentText)
            Text(start.formatted(.dateTime.day()))
                .font(.system(size: 20, weight: .semibold).monospacedDigit())
        }
        .frame(width: 44, height: 46)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.control))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        .opacity(isCancelled ? 0.7 : 1)
        .accessibilityHidden(true)
    }

    // MARK: - What it says

    /// What the message is about, if not simply an invitation.
    private var headline: (text: String, systemImage: String, tint: Color)? {
        switch state {
        case .cancelled: return ("This event was cancelled", "calendar.badge.minus", Theme.Palette.danger)
        case .outdated: return ("This invitation was updated — see the newer message", "clock.arrow.circlepath", Theme.Palette.flag)
        case .proposedTime: return ("\(guest) proposed another time", "clock", Theme.Palette.flag)
        case .answered:
            let response = invitation.answers.first?.response ?? .needsAction
            let word = switch response {
            case .accepted: "accepted"
            case .declined: "declined"
            case .tentative: "answered maybe"
            case .needsAction: "has not decided yet"
            }
            return ("\(guest) \(word)", EventCard.mark(response), EventCard.tint(response))
        default: return nil
        }
    }

    private var guest: String { invitation.answers.first?.displayName ?? "A guest" }

    /// Why there are no buttons, or what the guest wrote.
    private var note: String? {
        switch state {
        case .answered, .proposedTime: invitation.answers.first?.comment.map { "“\($0)”" }
        case .organizer: "You organize this event."
        case .notInCalendar: "This event is not in your calendar."
        case .lookupFailed: "Couldn’t look the event up in your calendar. It will appear here once the calendar is updated."
        case .noCalendar: "This account has no calendar here. Reply to the message to answer."
        case .readOnlyCalendar: "This calendar is read-only, so you can’t answer from here."
        case .notGuest: "You are not on the guest list of this event, so there is nothing to answer."
        case .canAnswer, .cancelled, .outdated, .lookingUp, .information: nil
        }
    }

    /// "Maya Chen invites you · 4 guests"
    private var people: String? {
        // An answer names only the guest who gave it.
        guard state != .answered, state != .proposedTime else { return nil }
        let count = event.attendees.filter { !$0.isResource }.count
        let guests = count == 0 ? nil : "\(count) guest\(count == 1 ? "" : "s")"
        let organizer = event.organizer.map { "Organized by \($0.displayName)" }
        let parts = [state == .organizer ? nil : organizer, guests].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Pieces

    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.s) {
                answers
                if state == .canAnswer { Spacer(minLength: Theme.Space.s) }
                show
            }
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                answers
                show
            }
        }
        .padding(.top, Theme.Space.xxs)
    }

    @ViewBuilder
    private var answers: some View {
        if state == .canAnswer {
            AnswerButtons(titles: AnswerButtons.actions, current: invitation.myResponse, hasKeys: hasKeys) { model.respond($0) }
        }
    }

    @ViewBuilder
    private var show: some View {
        if canShow {
            Button("Show in Calendar") { model.showInCalendar() }
                .buttonStyle(SubtleButtonStyle(tint: Theme.Palette.accentText))
                .fixedSize()
                .help("Show this day in the calendar")
        }
    }

    private func status(_ text: String, _ systemImage: String, _ tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemImage).font(Theme.Font.icon).foregroundStyle(tint).accessibilityHidden(true)
            Text(text).font(Theme.Font.bodyMedium).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text).foregroundStyle(Theme.Palette.textTertiary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    private func row(_ systemImage: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Image(systemName: systemImage)
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: 14)
                .accessibilityHidden(true)
            content().fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The three answers to an invitation; the present one is marked. In the mail and on the card of the event.
struct AnswerButtons: View {
    typealias Titles = (accepted: String, tentative: String, declined: String)
    static let actions: Titles = ("Accept", "Maybe", "Decline")
    static let words: Titles = ("Yes", "Maybe", "No")

    let titles: Titles
    let current: AttendeeResponse?
    var hasKeys = true
    let answer: (AttendeeResponse) -> Void

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            button(.accepted, titles.accepted, key: "Y")
            button(.tentative, titles.tentative, key: "M")
            button(.declined, titles.declined, key: "N")
        }
        .fixedSize()
    }

    private func button(_ response: AttendeeResponse, _ title: String, key: String) -> some View {
        Button { answer(response) } label: {
            HStack(spacing: 5) {
                if current == response { Image(systemName: EventCard.mark(response)).font(Theme.Font.smallIcon) }
                Text(title)
            }
        }
        .buttonStyle(AnswerButtonStyle(isCurrent: current == response))
        .help(ActionHint.text(title, key: hasKeys ? key : nil))
        .accessibilityAddTraits(current == response ? .isSelected : [])
    }

    private struct AnswerButtonStyle: ButtonStyle {
        let isCurrent: Bool

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(Theme.Font.smallMedium)
                .foregroundStyle(isCurrent ? Theme.Palette.accentText : Theme.Palette.textPrimary)
                .padding(.horizontal, 10)
                .frame(minWidth: 52, minHeight: 24, maxHeight: 24)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                    .fill(isCurrent ? Theme.Palette.accentSoft : configuration.isPressed ? Theme.Palette.hover : Theme.Palette.control))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                    .strokeBorder(isCurrent ? Theme.Palette.accentEdge : Theme.Palette.hairlineStrong, lineWidth: 1))
                .contentShape(Rectangle())
        }
    }
}
