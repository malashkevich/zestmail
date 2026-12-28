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

    struct Matches {
        var count: Int
        var isExpanded: Bool
        var toggle: () -> Void
    }

    @State private var isHovered = false

    private var title: String {
        if showRecipients {
            let names = MailFormat.addresses(row.to)
            return names.isEmpty ? "No Recipients" : "To: \(names)"
        }
        return row.from.first?.displayName ?? "Unknown Sender"
    }

    private var isUnread: Bool { !row.isRead }
    private var isCompact: Bool { session.preferences.value.listDensity == .compact }
    private var actions: RowActions { RowActions(session: session) }

    /// The selected and hovered background is a rounded rectangle set in from the column edges.
    static let inset: CGFloat = 8
    static let cornerRadius: CGFloat = 9
    /// The left gutter of a row, where the unread dot is. Section titles line up with the text after it.
    static let gutter: CGFloat = 20

    var body: some View {
        let _ = PerfCount.note(.rowBody)
        HStack(alignment: .top, spacing: 0) {
            mark
            VStack(alignment: .leading, spacing: 2) {
                titleLine
                subjectLine
                if !isCompact {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                        text(row.preview.isEmpty ? " " : row.preview)
                            .font(Theme.Font.rowPreview)
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .lineLimit(1)
                        noteLabel
                    }
                }
            }
        }
        .padding(.trailing, Theme.Space.m)
        .padding(.top, isCompact ? 6 : 9)
        .padding(.bottom, isCompact ? 7 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .fill(isSelected ? Theme.Palette.accentSoft : (isHovered ? Theme.Palette.hover : .clear))
                // Only the pointer is eased: the selection follows the keys at once.
                .motion(Motion.quick, value: isHovered)
        }
        .overlay {
            // Where the keyboard is while several rows are being chosen.
            if session.hasCursor(row.id) {
                RoundedRectangle(cornerRadius: Self.cornerRadius).strokeBorder(Theme.Palette.accent, lineWidth: 1)
            }
        }
        .overlay(alignment: .top) {
            // A separator from the row above, set in to the text; not needed next to a selected or hovered row.
            if showsDivider && !isSelected && !isHovered {
                Hairline().padding(.leading, Self.gutter).padding(.trailing, Theme.Space.m)
            }
        }
        .padding(.horizontal, Self.inset)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(isUnread ? "Unread" : "")
        .accessibilityActions { menu }
        .overlay(alignment: .topTrailing) {
            ZStack {
                if isHovered {
                    quickActions
                        .padding(.top, 5)
                        .padding(.trailing, Self.inset + 6)
                        // For VoiceOver the row itself has the same actions.
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .motion(Motion.quick, value: isHovered)
        }
        .onHover { isHovered = $0 }
        .contextMenu { menu }
        .mailboxPicker(session, at: .row(row.id), edge: .trailing)
        .laterPicker(session, at: .row(row.id), edge: .trailing)
        .draggableToSidebar(row, session: session)
    }

    /// The unread dot; once it is out, what kind of mail it was, in Seen.
    private var mark: some View {
        ZStack(alignment: .top) {
            Circle()
                .fill(Theme.Palette.accent)
                .frame(width: 7, height: 7)
                .padding(.leading, 8)
                .padding(.top, 5)
                .frame(width: Self.gutter, alignment: .leading)
                .scaleEffect(isUnread ? 1 : 0.4)
                .opacity(isUnread ? 1 : 0)
            if let category {
                Image(systemName: category.symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(width: Self.gutter, height: 16)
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
            Text(MailFormat.listDate(row.date))
                .font(isUnread ? Self.unreadTimeFont : Theme.Font.meta)
                .foregroundStyle(isUnread ? Theme.Palette.accentText : Theme.Palette.textTertiary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// The subject and, for a conversation, how many messages it has.
    private var subjectLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            text(row.subject.isEmpty ? "(No Subject)" : row.subject)
                .font(isUnread ? Theme.Font.rowSubject : Theme.Font.rowSubjectRead)
                .foregroundStyle(isUnread ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .lineLimit(1)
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
            // A compact row has no third line for it.
            if isCompact { noteLabel }
        }
    }

    @ViewBuilder private var noteLabel: some View {
        if let note {
            Spacer(minLength: 0)
            Text(note)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    private static let chipFont = SwiftUI.Font.system(size: 10.5, weight: .semibold).monospacedDigit()
    private static let chipRadius: CGFloat = 5
    private static let unreadTimeFont = SwiftUI.Font.system(size: 11.5, weight: .semibold).monospacedDigit()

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

    // MARK: - Actions

    private var quickActions: some View {
        HStack(spacing: 0) {
            if actions.canArchive {
                PlainIconButton(systemImage: "archivebox", help: ActionHint.text("Archive", key: "E")) {
                    act { session.archive($0, conversations: $1) }
                }
            }
            if actions.canRestore {
                PlainIconButton(systemImage: "tray.and.arrow.down",
                                help: actions.isJunk ? ActionHint.text("Not Spam", key: "!") : "Move to Inbox") {
                    act { session.moveToInbox($0, conversations: $1) }
                }
            }
            if actions.canTrash {
                PlainIconButton(systemImage: "trash", help: ActionHint.text("Move to Trash", key: "#")) {
                    act { session.trash($0, conversations: $1) }
                }
            }
            if actions.canDeletePermanently {
                PlainIconButton(systemImage: "trash", help: ActionHint.text("Delete Permanently…", key: "#")) {
                    act { session.askToDeletePermanently($0, conversations: $1) }
                }
            }
            PlainIconButton(systemImage: row.isFlagged ? "flag.fill" : "flag",
                            help: ActionHint.text(flagTitle, key: "S"),
                            tint: row.isFlagged ? Theme.Palette.flag : Theme.Palette.textSecondary) {
                toggleFlagged()
            }
            PlainIconButton(systemImage: (isPicked ? session.marks.hasUnread : isUnread) ? "envelope.open" : "envelope.badge",
                            help: ActionHint.text(readTitle, key: "U")) {
                toggleRead()
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.control)
            .shadow(color: Theme.Palette.shadow, radius: 4, y: 2))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
            .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
    }

    @ViewBuilder
    private var menu: some View {
        if actions.canArchive {
            Button("Archive") { act { session.archive($0, conversations: $1) } }
        }
        if actions.canTrash {
            Button("Move to Trash") { act { session.trash($0, conversations: $1) } }
        }
        if actions.canRestore {
            Button(actions.isJunk ? "Not Spam" : "Move to Inbox") { act { session.moveToInbox($0, conversations: $1) } }
        }
        if actions.canMarkJunk {
            Button("Mark as Spam") { act { session.markJunk($0, conversations: $1) } }
        }
        if isPicked ? session.canSnoozeSelected : actions.canSnooze && !isOnlyReminder {
            Button("Snooze…") { act { session.pickLater(.snooze, for: $0, conversations: $1, at: .row(row.id)) } }
        }
        if isPicked ? session.canUnsnoozeSelected : session.schedule.waiting(.snooze, for: row) != nil {
            Button("Unsnooze") { act { session.unsnooze($0, conversations: $1) } }
        }
        if isPicked ? session.canRemindSelected : actions.role == .sent || isOnlyReminder {
            Button("Remind If No Reply…") { act { session.pickLater(.remind, for: $0, conversations: $1, at: .row(row.id)) } }
        }
        if actions.canMove {
            Button("Move to…") { act { session.pickMailbox(.move, for: $0, conversations: $1, at: .row(row.id)) } }
        }
        if actions.canLabel {
            Button("Labels…") { act { session.pickMailbox(.labels, for: $0, conversations: $1, at: .row(row.id)) } }
        }
        if actions.canDeletePermanently {
            Button("Delete Permanently…", role: .destructive) { act { session.askToDeletePermanently($0, conversations: $1) } }
        }
        Divider()
        Button(flagTitle) { toggleFlagged() }
        Button(readTitle) { toggleRead() }
        // Importance, VIPs and notifications are about one sender.
        if isPicked { SelectionPolicyMenu(session: session) } else { PriorityMenu(session: session, row: row) }
    }

    /// The row is in the selection: its actions are about all of it.
    private var isPicked: Bool { session.isPicked(row.id) }

    /// It is in Inbox only because nobody has replied.
    private var isOnlyReminder: Bool { !session.search.isActive && session.messageList.isInbox && session.schedule.isOnlyReminder(row) }

    private func act(_ action: ([MessageID], Int?) -> Void) {
        let targets = session.targets(of: row.id)
        action(targets.messages, targets.conversations)
    }

    private func toggleFlagged() {
        if isPicked { session.toggleFlaggedSelected() } else { session.toggleFlagged(row.id) }
    }

    private func toggleRead() {
        if isPicked { session.toggleReadSelected() } else { session.toggleRead(row.id) }
    }

    private var flagTitle: String { (isPicked ? !session.marks.hasUnflagged : row.isFlagged) ? "Remove Flag" : "Flag" }
    private var readTitle: String { (isPicked ? session.marks.hasUnread : isUnread) ? "Mark as Read" : "Mark as Unread" }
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
