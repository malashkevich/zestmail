import SwiftUI
import ZestCore
import ZestStore

/// In the reader's place while several conversations are chosen: which ones, and what can be done with them.
struct SelectionSummary: View {
    let model: AppModel
    let session: MailSession

    private static let shownRows = 6

    var body: some View {
        let rows = session.pickedRows, count = session.selection.count
        VStack(spacing: Theme.Space.l) {
            Text("\(count) \(noun(count)) Selected")
                .font(Theme.Font.conversationTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
                .monospacedDigit()
            VStack(spacing: 0) {
                ForEach(Array(rows.prefix(Self.shownRows).enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Hairline().padding(.horizontal, Theme.Space.m) }
                    line(row)
                }
                let rest = count - min(rows.count, Self.shownRows)
                if rest > 0 {
                    Hairline().padding(.horizontal, Theme.Space.m)
                    Text("and \(rest) more")
                        .font(Theme.Font.small)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .frame(height: 34)
                }
            }
            .background(RoundedRectangle(cornerRadius: Theme.Radius.large).fill(Theme.Palette.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large).strokeBorder(Theme.Palette.cardEdge, lineWidth: 1))
            buttons
            Button("Clear Selection  Esc") { session.clearSelection() }
                .buttonStyle(.plain)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
        }
        .frame(maxWidth: 440)
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A search finds messages, a mailbox lists conversations.
    private func noun(_ count: Int) -> String {
        let isSearch = session.search.isActive
        return count == 1 ? (isSearch ? "Message" : "Conversation") : (isSearch ? "Messages" : "Conversations")
    }

    private func line(_ row: MessageRow) -> some View {
        HStack(spacing: Theme.Space.s) {
            Circle().fill(row.isRead ? .clear : Theme.Palette.accent).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(row.from.first?.displayName ?? "Unknown Sender")
                .font(row.isRead ? Theme.Font.body : Theme.Font.bodyMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
                .frame(width: 124, alignment: .leading)
            Text(row.subject.isEmpty ? "(No Subject)" : row.subject)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textSecondary)
            Spacer(minLength: 0)
            if row.isFlagged {
                Image(systemName: "flag.fill").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.flag).accessibilityLabel("Flagged")
            }
        }
        .lineLimit(1)
        .padding(.horizontal, Theme.Space.m)
        .frame(height: 34)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var buttons: some View {
        if let context = CommandContext(model) {
            let commands = CommandRegistry.all.filter { $0.isBulk && $0.isEnabled(context) }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.Space.s), GridItem(.flexible())], spacing: Theme.Space.s) {
                ForEach(commands) { command in
                    Button { command.perform(in: model) } label: {
                        HStack(spacing: Theme.Space.s) {
                            Image(systemName: command.icon).font(Theme.Font.smallIcon).frame(width: 16)
                            Text(command.title(context)).lineLimit(1).minimumScaleFactor(0.85)
                            Spacer(minLength: 0)
                            if let key = command.keys(model.preferences.value).first {
                                Text(key).font(Theme.Font.caption).foregroundStyle(Theme.Palette.textTertiary)
                            }
                        }
                    }
                    .buttonStyle(SubtleButtonStyle(height: 32))
                }
            }
        }
    }
}

/// After ⌘A: the list has more conversations than it shows.
struct SelectAllBar: View {
    let session: MailSession

    var body: some View {
        if let total = session.selectAllOffer {
            HStack(spacing: Theme.Space.s) {
                Text("\(session.selection.count) selected")
                    .font(Theme.Font.small)
                    .foregroundStyle(Theme.Palette.textSecondary)
                Spacer(minLength: 0)
                Button(title(total)) { session.selectEverything() }
                    .buttonStyle(.plain)
                    .font(Theme.Font.smallMedium)
                    .foregroundStyle(Theme.Palette.accentText)
                    .help(session.messageList.isComplete ? "" : "Older mail on the server isn’t included.")
            }
            .lineLimit(1)
            .padding(.leading, MessageRowView.inset + MessageRowView.gutter)
            .padding(.trailing, MessageRowView.inset + Theme.Space.m)
            .frame(height: 30)
        }
    }

    /// Only what is on this Mac can be chosen, and the button says so when that is not everything.
    private func title(_ total: Int) -> String {
        session.messageList.isComplete ? "Select All \(total) in \(session.selectedMailboxTitle)" : "Select All \(total) on This Mac"
    }
}
