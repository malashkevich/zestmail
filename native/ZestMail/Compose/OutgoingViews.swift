import SwiftUI
import ZestStore

/// The banner at the bottom of the window after "Send": a turning ring until the message is sent, with an Undo button while it can
/// be taken back, then a confirmation.
struct OutgoingToast: View {
    enum State: Equatable {
        /// Can still be taken back.
        case queued(DraftID)
        /// On its way to the server.
        case sending(DraftID)
        case sent
    }
    let state: State
    /// Where it is sent from, if that mailbox is not the one on the screen.
    var mailbox: String?
    let undo: (DraftID) -> Void

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            switch state {
            case let .queued(id):
                progress
                Button("Undo") { undo(id) }
                    .buttonStyle(TextButtonStyle.banner)
                    .fontWeight(.semibold)
                    .help("Return the message to editing")
            case .sending: progress
            case .sent:
                Label { Text(mailbox.map { "Message sent from \($0)" } ?? "Message sent") } icon: {
                    SentMark()
                }
            }
        }
        .toastFrame()
    }

    private var progress: some View {
        HStack(spacing: Theme.Space.s) {
            ActivityRing(tint: Theme.Palette.zest)
            Text(mailbox.map { "Sending from \($0)…" } ?? "Sending…").lineLimit(1)
        }
    }
}

/// The check mark arrives a moment after the text: the message has left.
private struct SentMark: View {
    @State private var isShown = false

    var body: some View {
        Image(systemName: "checkmark")
            .opacity(isShown ? 1 : 0)
            .scaleEffect(isShown ? 1 : 0.4)
            .onAppear { withMotion(Motion.confirm) { isShown = true } }
    }
}

/// Sending a message that may have been sent already: the same question above the list and in the compose window.
enum SendAgainQuestion {
    static let title = "Send this message again?"
    static let text = "It may already have been delivered, so the recipient could get it twice."
    static let button = "Send Again"
}

/// Messages that are not on the server yet, above the list. Unsent ones are visible in any mailbox, the rest in
/// drafts.
struct LocalDraftsStrip: View {
    @Bindable var session: MailSession

    var body: some View {
        VStack(spacing: 0) {
            ForEach(session.visibleLocalDrafts) { item in
                VStack(alignment: .leading, spacing: 6) {
                    summary(item)
                    if item.mayHaveBeenSent { decision(item) }
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, item.mayHaveBeenSent ? Theme.Space.s : 6)
                .background(Theme.Palette.sectionBar)
                .overlay(alignment: .bottom) { Hairline() }
            }
        }
        .alert(title, isPresented: Binding { session.draftQuestion != nil } set: { if !$0 { session.draftQuestion = nil } },
               presenting: session.draftQuestion) { question in
            switch question {
            case let .sendAgain(id): Button(SendAgainQuestion.button) { session.sendAgain(id) }
            case let .discardScheduled(id): Button("Delete", role: .destructive) { session.discardLocalDraft(id) }
            case let .discard(id): Button("Discard", role: .destructive) { session.discardLocalDraft(id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { question in
            switch question {
            case .sendAgain: Text(SendAgainQuestion.text)
            case .discardScheduled: Text("It won’t be sent. You can’t undo this.")
            case .discard: Text("The message may already have been delivered. Discarding removes it only from this Mac and your drafts.")
            }
        }
    }

    private var title: String {
        switch session.draftQuestion {
        case .discard: "Discard this message?"
        case .discardScheduled: "Delete this scheduled message?"
        case .sendAgain, nil: SendAgainQuestion.title
        }
    }

    private func summary(_ item: DraftItem) -> some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: isProblem(item) ? "exclamationmark.triangle.fill" : "square.and.pencil")
                .font(Theme.Font.smallIcon)
                .foregroundStyle(isProblem(item) ? Theme.Palette.flag : Theme.Palette.textTertiary)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.content.subject.isEmpty ? "(No Subject)" : item.content.subject)
                    .font(Theme.Font.smallMedium)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                Text(status(item))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    // The user has to decide by this text, so all of it is shown.
                    .lineLimit(item.mayHaveBeenSent ? 6 : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if canOpen(item) {
                Button("Open") { session.openLocalDraft(item.id) }.buttonStyle(SubtleButtonStyle())
            }
        }
    }

    /// Nobody but the user can find out whether the message arrived.
    @ViewBuilder private func decision(_ item: DraftItem) -> some View {
        if session.savingToSent.contains(item.id) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Saving to Sent…").font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary)
            }
            .frame(height: 24)
        } else {
            if let problem = session.savingProblems[item.id] {
                Text("Couldn’t save a copy to Sent. \(problem)")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            decisionButtons(item)
        }
    }

    private func decisionButtons(_ item: DraftItem) -> some View {
        HStack(spacing: 6) {
            Button("Send Again") { session.draftQuestion = .sendAgain(item.id) }
                .help("Send the message once more")
            Button("Mark as Sent") { session.markAsSent(item.id) }
                .help("The message has arrived: remove it from here")
            Button("Discard") { session.draftQuestion = .discard(item.id) }
                .help("Remove the message without sending it")
        }
        .buttonStyle(SubtleButtonStyle())
        .lineLimit(1)
        .fixedSize()
    }

    private func isProblem(_ item: DraftItem) -> Bool {
        switch item.state {
        case .failed, .editing(problem: .some): true
        default: false
        }
    }

    private func canOpen(_ item: DraftItem) -> Bool {
        item.state != .sending && item.state != .checking && !session.savingToSent.contains(item.id)
    }

    private func status(_ item: DraftItem) -> String {
        switch item.state {
        case .editing(nil): "Draft waiting to sync"
        case let .editing(problem?): "Draft not saved to the server. \(problem)"
        case .queued: "Waiting to be sent"
        case .sending: "Sending…"
        case .checking: "Checking whether this message was sent"
        case let .failed(reason): "\(item.mayHaveBeenSent ? "May have been sent." : "Not sent.") \(reason)"
        }
    }
}
