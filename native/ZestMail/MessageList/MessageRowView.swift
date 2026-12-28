import ZestCore
import ZestSearch
import ZestStore
import SwiftUI

/// A message list row. On hover, quick actions replace the date; the same ones are in the context menu.
struct MessageRowView: View {
    let row: MessageRow
    let showRecipients: Bool
    let isSelected: Bool
    let session: MailSession
    /// The keyboard is on this row while several are being chosen.
    var hasCursor = false
    /// Highlighting of the query words; nil outside search.
    var highlighter: SearchHighlighter?
    /// A note at the end of the row: why the message is important or how it matched the query.
    var note: String?
    /// What kind of mail it is, where the section does not say it.
    var category: InboxCategory?
    /// The other found messages of the conversation: how many there are and whether they are shown.
    var matches: Matches?
    /// A hairline above the row. The list turns it off for the first row of a section and for the row under
    /// the selected one.
    var showsDivider = true
    /// Today, which the date of the row depends on.
    let day: Date

    struct Matches {
        var count: Int
        var isExpanded: Bool
        var toggle: @MainActor () -> Void
    }

    private var title: String {
        if showRecipients {
            let names = MailFormat.addresses(row.to)
            return names.isEmpty ? "No Recipients" : "To: \(names)"
        }
        return row.from.first?.displayName ?? "Unknown Sender"
    }

    private var isUnread: Bool { !row.isRead }
    private var isCompact: Bool { session.preferences.value.listDensity == .compact }
    private var commands: RowCommands { RowCommands(session: session, row: row) }

    /// A section of the list is a card, set in from the column edges as far as the search field above it.
    static let cardMargin: CGFloat = 12
    static let cardRadius: CGFloat = 12
    /// The selected and hovered background is a rounded rectangle set in from the edges of the card.
    static let cardInset: CGFloat = 4
    /// The same background, from the column edges: bars above the list line up with it.
    static let inset: CGFloat = cardMargin + cardInset
    static let cornerRadius: CGFloat = cardRadius - cardInset
    /// The left gutter of a row, where the unread dot is. Section titles line up with the text after it.
    static let gutter: CGFloat = 18

    var body: some View {
        let _ = PerfCount.note(.rowBody)
        HStack(alignment: .top, spacing: 0) {
            mark
            VStack(alignment: .leading, spacing: isCompact ? 2 : 3) {
                titleLine
                subjectLine
                if !isCompact {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                        text(row.preview.isEmpty ? " " : row.preview)
                            .font(Theme.Font.rowPreview)
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        noteLabel
                    }
                }
            }
        }
        .padding(.trailing, Theme.Space.m)
        .padding(.vertical, isCompact ? 6 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(RowFrame(isSelected: isSelected, isUnread: isUnread, hasCursor: hasCursor, showsDivider: showsDivider, commands: commands))
        .contextMenu { RowMenu(commands: commands) }
        .background { RowPopovers(session: session, message: row.id) }
        .draggableToSidebar(row, session: session)
    }

    /// The unread dot; once it is out, what kind of mail it was, in Seen.
    private var mark: some View {
        ZStack(alignment: .top) {
            Circle()
                .fill(Theme.Palette.accent)
                .frame(width: 7, height: 7)
                .padding(.leading, 6)
                .padding(.top, 6)
                .frame(width: Self.gutter, alignment: .leading)
                .scaleEffect(isUnread ? 1 : 0.4)
                .opacity(isUnread ? 1 : 0)
            if let category {
                Image(systemName: category.symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(width: Self.gutter, height: 18)
                    .transition(.opacity)
                    .help(category.title)
            }
        }
        .frame(width: Self.gutter)
        .motion(Motion.quick, value: isUnread)
        .accessibilityHidden(true)
    }

    private var titleLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            text(title)
                .font(isUnread ? Theme.Font.rowSender : Theme.Font.rowSenderRead)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
            if let matches {
                Button(action: matches.toggle) {
                    HStack(spacing: 3) {
                        Text("\(matches.count) more")
                        Image(systemName: matches.isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                    }
                    .font(Self.chipFont)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .overlay(RoundedRectangle(cornerRadius: Self.chipRadius)
                        .strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(matches.isExpanded ? "Hide other matches in this conversation" : "Show other matches in this conversation")
            }
            Spacer(minLength: Theme.Space.xs)
            if row.hasInvitation {
                Image(systemName: "calendar")
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .accessibilityLabel("Has an invitation")
            }
            if row.hasAttachments {
                Image(systemName: "paperclip")
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .accessibilityLabel("Has attachments")
            }
            if row.isFlagged {
                Image(systemName: "flag.fill")
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.flag)
                    .accessibilityLabel("Flagged")
            }
            // The dot and the weight of the sender say that it is unread; the date stays quiet.
            Text(MailFormat.listDate(row.date))
                .font(Theme.Font.meta)
                .foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// The subject and, for a conversation, how many messages it has.
    private var subjectLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            text(row.subject.isEmpty ? "(No Subject)" : row.subject)
                .font(isUnread ? Theme.Font.rowSubject : Theme.Font.rowSubjectRead)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
            // What follows ends where the dates do.
            Spacer(minLength: 0)
            // A compact row has no third line for it.
            if isCompact { noteLabel }
            if matches == nil, row.threadMessageCount > 1, highlighter == nil {
                Text("\(row.threadMessageCount)")
                    .font(Self.chipFont)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .background(RoundedRectangle(cornerRadius: Self.chipRadius).fill(Theme.Palette.pressed))
                    .fixedSize()
                    .accessibilityLabel("\(row.threadMessageCount) messages in conversation")
            }
            if session.isMuted(row) {
                Text("Muted")
                    .font(Self.chipFont)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .background(RoundedRectangle(cornerRadius: Self.chipRadius).fill(Theme.Palette.pressed))
                    .fixedSize()
            }
        }
    }

    @ViewBuilder private var noteLabel: some View {
        if let note {
            Text(note)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    private static let chipFont = SwiftUI.Font.system(size: 10.5, weight: .semibold).monospacedDigit()
    private static let chipRadius: CGFloat = 5

    /// Text with marked matches.
    private func text(_ string: String) -> Text {
        guard let highlighter else { return Text(string) }
        var result = AttributedString()
        for part in highlighter.parts(of: string) {
            var piece = AttributedString(part.text)
            if part.isHit {
                // Dark green on the pale accent in the light theme, lime on deep green in the dark one. On a
                // selected row, which has the pale accent itself, the mark is a step stronger.
                piece.swiftUI.foregroundColor = Theme.Palette.accentText
                piece.swiftUI.backgroundColor = isSelected ? Theme.Palette.accentEdge : Theme.Palette.accentSoft
            }
            result += piece
        }
        return Text(result)
    }
}

/// The background of a row and everything that the pointer changes in it. Apart from the row: while the list is scrolled, the
/// pointer goes over every row that passes, and the texts have nothing to do with it.
private struct RowFrame: ViewModifier {
    let isSelected: Bool
    let isUnread: Bool
    let hasCursor: Bool
    let showsDivider: Bool
    let commands: RowCommands

    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: MessageRowView.cornerRadius)
                    .fill(isSelected ? Theme.Palette.accentSoft : (isHovered ? Theme.Palette.hover : .clear))
                    // Only the pointer is eased: the selection follows the keys at once.
                    .motion(Motion.quick, value: isHovered)
            }
            .overlay {
                // Where the keyboard is while several rows are being chosen.
                if hasCursor {
                    RoundedRectangle(cornerRadius: MessageRowView.cornerRadius).strokeBorder(Theme.Palette.accent, lineWidth: 1)
                }
            }
            .overlay(alignment: .top) {
                // A separator from the row above, set in to the text; not needed next to a selected or hovered row.
                if showsDivider && !isSelected && !isHovered {
                    Hairline().padding(.leading, MessageRowView.gutter).padding(.trailing, Theme.Space.m)
                }
            }
            .padding(.horizontal, MessageRowView.cardInset)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityValue(isUnread ? "Unread" : "")
            .accessibilityActions { RowMenu(commands: commands) }
            .overlay(alignment: .topTrailing) {
                ZStack {
                    if isHovered {
                        RowQuickActions(commands: commands)
                            .padding(.top, 6)
                            .padding(.trailing, MessageRowView.cardInset + 6)
                            // For VoiceOver the row itself has the same actions.
                            .accessibilityHidden(true)
                            .transition(.opacity)
                    }
                }
                .motion(Motion.quick, value: isHovered)
            }
            .onHover { isHovered = $0 }
    }
}

/// Without the closure of `matches`: for the same row it does the same. Marked words are not compared, only searches have them.
extension MessageRowView: Equatable {
    nonisolated static func == (a: MessageRowView, b: MessageRowView) -> Bool {
        a.row == b.row && a.showRecipients == b.showRecipients && a.isSelected == b.isSelected && a.session === b.session
            && a.hasCursor == b.hasCursor && a.highlighter == nil && b.highlighter == nil && a.note == b.note && a.category == b.category
            && a.matches?.count == b.matches?.count && a.matches?.isExpanded == b.matches?.isExpanded
            && a.showsDivider == b.showsDivider && a.day == b.day
    }
}

// MARK: - Actions

/// What the quick actions and the menu of a row do. They depend on the mailbox and on everything that is selected, so they are
/// views of their own: the row is not drawn again because of what is seen only under the pointer.
@MainActor
private struct RowCommands {
    let session: MailSession
    let row: MessageRow

    var actions: RowActions { RowActions(session: session) }
    var isUnread: Bool { !row.isRead }

    /// The row is in the selection: its actions are about all of it.
    var isPicked: Bool { session.isPicked(row.id) }

    /// It is in Inbox only because nobody has replied.
    var isOnlyReminder: Bool { !session.search.isActive && session.messageList.isInbox && session.schedule.isOnlyReminder(row) }

    func act(_ action: ([MessageID], Int?) -> Void) {
        let targets = session.targets(of: row.id)
        action(targets.messages, targets.conversations)
    }

    func toggleFlagged() {
        if isPicked { session.toggleFlaggedSelected() } else { session.toggleFlagged(row.id) }
    }

    func toggleRead() {
        if isPicked { session.toggleReadSelected() } else { session.toggleRead(row.id) }
    }

    var flagTitle: String { (isPicked ? !session.marks.hasUnflagged : row.isFlagged) ? "Remove Flag" : "Flag" }
    var readTitle: String { (isPicked ? session.marks.hasUnread : isUnread) ? "Mark as Read" : "Mark as Unread" }
}

private struct RowQuickActions: View {
    let commands: RowCommands

    var body: some View {
        let session = commands.session, row = commands.row
        HStack(spacing: 0) {
            if commands.actions.canArchive {
                PlainIconButton(systemImage: "archivebox", help: ActionHint.text("Archive", key: "E")) {
                    commands.act { session.archive($0, conversations: $1) }
                }
            }
            if commands.actions.canRestore {
                PlainIconButton(systemImage: "tray.and.arrow.down",
                                help: commands.actions.isJunk ? ActionHint.text("Not Spam", key: "!") : "Move to Inbox") {
                    commands.act { session.moveToInbox($0, conversations: $1) }
                }
            }
            if commands.actions.canTrash {
                PlainIconButton(systemImage: "trash", help: ActionHint.text("Move to Trash", key: "#")) {
                    commands.act { session.trash($0, conversations: $1) }
                }
            }
            if commands.actions.canDeletePermanently {
                PlainIconButton(systemImage: "trash", help: ActionHint.text("Delete Permanently…", key: "#")) {
                    commands.act { session.askToDeletePermanently($0, conversations: $1) }
                }
            }
            PlainIconButton(systemImage: row.isFlagged ? "flag.fill" : "flag",
                            help: ActionHint.text(commands.flagTitle, key: "S"),
                            tint: row.isFlagged ? Theme.Palette.flag : Theme.Palette.textSecondary) {
                commands.toggleFlagged()
            }
            PlainIconButton(systemImage: (commands.isPicked ? session.marks.hasUnread : commands.isUnread) ? "envelope.open" : "envelope.badge",
                            help: ActionHint.text(commands.readTitle, key: "U")) {
                commands.toggleRead()
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.control)
            .shadow(color: Theme.Palette.shadow, radius: 4, y: 2))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
            .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
    }
}

private struct RowMenu: View {
    let commands: RowCommands

    var body: some View {
        let session = commands.session, row = commands.row
        if commands.actions.canArchive {
            Button("Archive") { commands.act { session.archive($0, conversations: $1) } }
        }
        if commands.actions.canTrash {
            Button("Move to Trash") { commands.act { session.trash($0, conversations: $1) } }
        }
        if commands.actions.canRestore {
            Button(commands.actions.isJunk ? "Not Spam" : "Move to Inbox") { commands.act { session.moveToInbox($0, conversations: $1) } }
        }
        if commands.actions.canMarkJunk {
            Button("Mark as Spam") { commands.act { session.markJunk($0, conversations: $1) } }
        }
        if commands.isPicked ? session.canSnoozeSelected : commands.actions.canSnooze && !commands.isOnlyReminder {
            Button("Snooze…") { commands.act { session.pickLater(.snooze, for: $0, conversations: $1, at: .row(row.id)) } }
        }
        if commands.isPicked ? session.canUnsnoozeSelected : session.schedule.waiting(.snooze, for: row) != nil {
            Button("Unsnooze") { commands.act { session.unsnooze($0, conversations: $1) } }
        }
        if commands.isPicked ? session.canRemindSelected : commands.actions.role == .sent || commands.isOnlyReminder {
            Button("Remind If No Reply…") { commands.act { session.pickLater(.remind, for: $0, conversations: $1, at: .row(row.id)) } }
        }
        if commands.actions.canMove {
            Button("Move to…") { commands.act { session.pickMailbox(.move, for: $0, conversations: $1, at: .row(row.id)) } }
        }
        if commands.actions.canLabel {
            Button("Labels…") { commands.act { session.pickMailbox(.labels, for: $0, conversations: $1, at: .row(row.id)) } }
        }
        if commands.actions.canDeletePermanently {
            Button("Delete Permanently…", role: .destructive) { commands.act { session.askToDeletePermanently($0, conversations: $1) } }
        }
        Divider()
        Button(commands.flagTitle) { commands.toggleFlagged() }
        Button(commands.readTitle) { commands.toggleRead() }
        // Importance, VIPs and notifications are about one sender.
        if commands.isPicked { SelectionPolicyMenu(session: session) } else { PriorityMenu(session: session, row: row) }
    }
}

/// Where the popovers of a row come from: the size of the row, and nothing to see.
private struct RowPopovers: View {
    let session: MailSession
    let message: MessageID

    var body: some View {
        Color.clear
            .mailboxPicker(session, at: .row(message), edge: .trailing)
            .laterPicker(session, at: .row(message), edge: .trailing)
    }
}

/// Smart Inbox items: the message's importance, its section and a VIP sender. Shared by the list row and the reader.
struct PriorityMenu: View {
    let session: MailSession
    let row: MessageRow

    var body: some View {
        let list = session.messageList
        let classification = list.classifications[row.id]
        let sender = row.from.first.flatMap { session.isOwn($0) || !$0.isValid ? nil : $0 }
        if classification != nil || sender != nil { Divider() }
        if let classification {
            if list.isInImportant(row.id) {
                Button("Mark as Not Important") { session.setImportant(row.id, false) }
            } else {
                Button("Mark as Important") { session.setImportant(row.id, true) }
            }
            if classification.isManual {
                Button("Use Automatic Priority") { session.setImportant(row.id, nil) }
            }
            CategoryMenu(session: session, row: row, classification: classification, sender: sender)
        }
        if let sender {
            let isVIP = session.isVIP(sender)
            Button(isVIP ? "Remove Sender from VIPs" : "Make Sender a VIP") { session.setVIP(sender, !isVIP) }
        }
        SenderPolicyMenu(session: session, row: row)
    }
}
