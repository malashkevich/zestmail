import SwiftUI
import ZestCore
import ZestStore

/// The list of scheduled messages or of reminders, in the place of a mailbox's messages.
struct SchedulePlaceView: View {
    let session: MailSession
    let place: SchedulePlace

    var body: some View {
        let items = session.schedule.items(in: place)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(place == .scheduled
                    ? "These go out only while \(Brand.name) is running. Until then they are also in your drafts."
                    : "A conversation returns to the top of Inbox if nobody has replied by then. Works while \(Brand.name) is running.")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, MessageRowView.inset + MessageRowView.gutter)
                    .padding(.top, Theme.Space.s)
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    ScheduledRow(session: session, item: item, showsDivider: index > 0)
                        .cardSlice(top: index == 0, bottom: index == items.count - 1)
                }
            }
            .padding(.bottom, Theme.Space.s)
        }
        .scrollContentBackground(.hidden)
        .overlay {
            if items.isEmpty {
                StateMessage(systemImage: place.systemImage, title: place == .scheduled ? "Nothing Scheduled" : "No Reminders",
                             message: place == .scheduled ? "To send a message later, use the arrow next to Send." : "To be reminded, use the bell next to Send.")
            }
        }
    }
}

private struct ScheduledRow: View {
    let session: MailSession
    let item: ScheduledItem
    let showsDivider: Bool

    @State private var isHovered = false
    @State private var isRescheduling = false

    var body: some View {
        let isSelected = item.message != nil && session.selectedMessageID == item.message
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.people.isEmpty ? "No Recipients" : "To: \(MailFormat.addresses(item.people))")
                    .font(Theme.Font.rowSenderRead)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Space.xs)
                Text(MailFormat.laterDate(item.due))
                    .font(Theme.Font.meta)
                    .foregroundStyle(item.state == .late ? Theme.Palette.danger : Theme.Palette.accentText)
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(item.subject.isEmpty ? "(No Subject)" : item.subject)
                .font(Theme.Font.rowSubjectRead)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(1)
            HStack(spacing: 6) {
                if let draft = item.draft {
                    Button("Edit") { session.openLocalDraft(draft) }
                        .help("Return the message to editing. It will no longer be scheduled.")
                    Button("Reschedule…") { isRescheduling = true }
                        .reschedulePicker(session, draft: draft, isPresented: $isRescheduling)
                    Button("Send Now") { session.sendNow(draft) }
                } else {
                    Button("Cancel Reminder") { session.cancelReminder(item) }
                }
            }
            .buttonStyle(SubtleButtonStyle())
            .lineLimit(1)
            .fixedSize()
            .padding(.top, 5)
        }
        .padding(.leading, MessageRowView.gutter)
        .padding(.trailing, Theme.Space.m)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MessageRowView.cornerRadius)
            .fill(isSelected ? Theme.Palette.accentSoft : isHovered && item.message != nil ? Theme.Palette.hover : .clear)
            .pointerMotion(Motion.quick, value: isSelected))
        .overlay(alignment: .top) {
            if showsDivider { Hairline().padding(.leading, MessageRowView.gutter).padding(.trailing, Theme.Space.m) }
        }
        .padding(.horizontal, MessageRowView.cardInset)
        .contentShape(Rectangle())
        .onTapGesture { if let message = item.message { session.openConversation(message) } }
        .trackingHover($isHovered)
        .contextMenu {
            if let draft = item.draft {
                Button("Edit") { session.openLocalDraft(draft) }
                Button("Send Now") { session.sendNow(draft) }
                Divider()
                Button("Delete Message…", role: .destructive) { session.draftQuestion = .discardScheduled(draft) }
            } else {
                Button("Cancel Reminder") { session.cancelReminder(item) }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

extension View {
    func reschedulePicker(_ session: MailSession, draft: DraftID, isPresented: Binding<Bool>) -> some View {
        popover(isPresented: isPresented, arrowEdge: .bottom) {
            let times = LaterTimes(session.preferences)
            LaterPickerView(prompt: "Send at…", choices: times.sendChoices(), times: times,
                            choose: { isPresented.wrappedValue = false; session.reschedule(draft, at: $0) },
                            cancel: { isPresented.wrappedValue = false })
        }
    }
}

/// Above every list: scheduled messages that were not sent in time ask what to do.
struct LateSendsStrip: View {
    let session: MailSession

    var body: some View {
        ForEach(session.schedule.lateSends) { item in
            if let draft = item.draft { LateSend(session: session, item: item, draft: draft) }
        }
    }

    private struct LateSend: View {
        let session: MailSession
        let item: ScheduledItem
        let draft: DraftID
        @State private var isRescheduling = false

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: Theme.Space.s) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(Theme.Font.smallIcon)
                        .foregroundStyle(Theme.Palette.flag)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.subject.isEmpty ? "(No Subject)" : item.subject)
                            .font(Theme.Font.smallMedium)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .lineLimit(1)
                        Text(item.problem.map { "Couldn’t be sent as scheduled. \($0)" }
                            ?? "Not sent: it was scheduled for \(MailFormat.laterDate(item.due)), and that time was missed. Send it now?")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 6) {
                    Button("Send Now") { session.sendNow(draft) }
                    Button("Reschedule…") { isRescheduling = true }
                        .reschedulePicker(session, draft: draft, isPresented: $isRescheduling)
                    Button("Edit") { session.openLocalDraft(draft) }
                }
                .buttonStyle(SubtleButtonStyle())
                .lineLimit(1)
                .fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.s)
            .background(Theme.Palette.sectionBar)
            .overlay(alignment: .bottom) { Hairline() }
        }
    }
}
