import ZestCore
import ZestStore
import SwiftUI

/// The other messages of the thread, above or below the open one.
struct ConversationCards: View {
    let session: MailSession
    let messages: ArraySlice<ConversationMessage>

    var body: some View {
        ForEach(messages) { ConversationCard(session: session, message: $0) }
    }
}

/// One message of the thread. The sheet is the same one, folded or not: it grows and shrinks, and what is on it changes under the clip.
private struct ConversationCard: View {
    let session: MailSession
    let message: ConversationMessage
    @State private var isHovered = false

    var body: some View {
        let _ = PerfCount.note(.cardBody)
        let reader = session.conversation.expanded.contains(message.id) ? session.conversation.reader(for: message.id) : nil
        ZStack(alignment: .top) {
            if let reader, let header = reader.header {
                ExpandedCard(session: session, reader: reader, header: header).transition(.opacity)
            } else {
                CollapsedCard(session: session, message: message).transition(.opacity)
            }
        }
        .modifier(CardChrome(isRaised: reader?.header != nil || isHovered))
        .trackingHover($isHovered)
    }
}

/// A message as a sheet on the desk: no frame, a thin contact shadow and a wide soft one. Folded messages lie flat and
/// rise under the pointer, so the open ones come first to the eye.
struct CardChrome: ViewModifier {
    var isRaised = true

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.medium)
        content
            .background(shape.fill(Theme.Palette.card))
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.Palette.cardEdge, lineWidth: 1).allowsHitTesting(false))
            // The shadow belongs to the empty shape, so that it is not recomputed from the text.
            .background(shape.fill(Theme.Palette.card)
                .shadow(color: Theme.Palette.shadow, radius: 1, y: 1)
                .shadow(color: isRaised ? Theme.Palette.shadow : .clear, radius: 10, y: 4))
    }
}

/// One line: who, how the message begins, when. A click opens it in place.
private struct CollapsedCard: View {
    let session: MailSession
    let message: ConversationMessage

    var body: some View {
        let row = message.row, sender = row.from.first
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    SenderAvatar(address: sender, size: 24)
                    Text(session.isOwn(sender) ? "You" : sender?.displayName ?? "Unknown Sender")
                        .font(row.isRead ? Theme.Font.rowSenderRead : Theme.Font.rowSender)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if row.isDraft {
                        Text("Draft").font(Theme.Font.caption).foregroundStyle(Theme.Palette.danger).fixedSize()
                    }
                    Text(row.preview)
                        .font(Theme.Font.rowPreview)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if row.hasInvitation {
                        Image(systemName: "calendar").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.textTertiary)
                            .accessibilityLabel("Has an invitation")
                    }
                    if row.hasAttachments {
                        Image(systemName: "paperclip").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.textTertiary)
                            .accessibilityLabel("Has attachments")
                    }
                    if row.isFlagged {
                        Image(systemName: "flag.fill").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.flag)
                            .accessibilityLabel("Flagged")
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(row.isDraft ? "Edit Draft" : "Show Message")
            HubspotBadge(session: session, id: row.id)
            Text(MailFormat.listDate(row.date))
                .font(Theme.Font.small.monospacedDigit())
                .foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(1)
                .fixedSize()
                .help(MailFormat.fullDate(row.date))
        }
        .padding(.horizontal, Theme.Space.m)
        .frame(height: 44)
    }

    private func open() {
        if message.row.isDraft { return session.editDraft(message.id) }
        withMotion(Motion.layout) { session.conversation.expand(message.id) }
        if !message.row.isRead { session.setRead([message.id], true) }
    }
}

private struct ExpandedCard: View {
    let session: MailSession
    let reader: ReaderModel
    let header: ReaderModel.Header

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MessageHeaderView(header: header, onCollapse: collapse)
                .accessibilityAction(named: "Collapse", collapse)
            if case let .failed(_, problem) = reader.state {
                MessageProblem(problem: problem) { reader.retry() }.frame(height: 220)
            } else {
                MessageBody(reader: reader, header: header, content: reader.content)
            }
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.bottom, Theme.Space.m)
    }

    private func collapse() { withMotion(Motion.layout) { session.conversation.collapse(header.id) } }
}

/// Whether this message of the conversation is in HubSpot. A click shows it in the panel, where it can be logged.
/// Only beside the open panel: without it HubSpot is not asked about anything.
struct HubspotBadge: View {
    let session: MailSession
    let id: MessageID
    @State private var isHovered = false

    var body: some View {
        if session.conversation.isConversation, let hubspot = session.hubspot, hubspot.isPanelShown, let state = hubspot.logState(of: id) {
            let isFocused = (session.conversation.focusedID ?? session.conversation.openID) == id
            Button { session.conversation.focus(id) } label: {
                HStack(spacing: 4) {
                    HubspotMark(size: 13)
                        .foregroundStyle(state == .logged ? Theme.Palette.hubspot : Theme.Palette.textTertiary)
                    switch state {
                    case .checking: ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12)
                    case .logged: Image(systemName: "checkmark").foregroundStyle(Theme.Palette.accent)
                    case .notLogged: Image(systemName: "circle.dashed").foregroundStyle(Theme.Palette.textTertiary)
                    case .unknown: Image(systemName: "questionmark").foregroundStyle(Theme.Palette.textTertiary)
                    }
                }
                .font(Theme.Font.smallIcon)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.small)
                    .fill(isFocused || isHovered ? Theme.Palette.hubspot.opacity(0.12) : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .trackingHover($isHovered)
            .help(title(state) + (isFocused ? "" : ". Click to show it in the HubSpot panel."))
            .accessibilityLabel(title(state))
        }
    }

    private func title(_ state: HubspotModel.LogState) -> String {
        switch state {
        case .checking: "Checking HubSpot"
        case .logged: "Logged to HubSpot"
        case .notLogged: "Not logged to HubSpot"
        case .unknown: "Couldn’t check HubSpot"
        }
    }
}
