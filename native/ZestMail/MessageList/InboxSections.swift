import SwiftUI
import ZestCore
import ZestSmartInbox
import ZestStore

extension InboxGroup {
    var title: String {
        switch self {
        case .important: "Important"
        case .people: "People"
        case .notifications: "Notifications"
        case .newsletters: "Newsletters"
        case .new: "New"
        case .seen: "Seen"
        }
    }

    var symbol: String {
        switch self {
        case .important: "star"
        case .new: "tray"
        case .seen: "envelope.open"
        case .people, .notifications, .newsletters: category?.symbol ?? "tray"
        }
    }
}

extension InboxCategory {
    var symbol: String {
        switch self {
        case .people: "person"
        case .notifications: "bell"
        case .newsletters: "newspaper"
        }
    }
}

/// The top of the card of an inbox section. A click folds the section; the round button at the end marks all of it as read.
/// In Classic mode it is only a title, as in every other mailbox.
struct InboxSectionHeader: View {
    let kind: ListSection.Kind
    let count: Int
    /// nil: it can't be folded.
    let isCollapsed: Bool?
    let session: MailSession

    @State private var isHovered = false

    var body: some View {
        if let isCollapsed {
            HStack(spacing: 0) {
                Button { session.messageList.toggleCollapsed(kind) } label: { label(isCollapsed) }
                    .buttonStyle(.plain)
                    .help(isCollapsed ? "Show Messages" : "Hide Messages")
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
                if MailSession.markableSections.contains(kind) {
                    MarkSectionButton(title: kind.title, isEnabled: session.canMarkRead(kind)) { session.markRead(kind) }
                }
            }
            .padding(.leading, MessageRowView.cardInset)
            // The button is as wide as it is easy to hit; its circle ends where the dates of the rows do.
            .padding(.trailing, MessageRowView.cardInset + Theme.Space.m - MarkSectionButton.slack)
            .frame(height: SectionBar.height)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) { if !isCollapsed { Hairline() } }
            .onHover { isHovered = $0 }
        } else {
            SectionBar(title: kind.title, count: shownCount)
        }
    }

    /// How much there is to read. Seen has no number: it grows as older mail is loaded, and nothing is done about it.
    private var shownCount: Int? { kind == .seen ? nil : count }

    private func label(_ isCollapsed: Bool) -> some View {
        HStack(spacing: 0) {
            // In the place of the unread dot of the rows, so the titles line up with the senders. The same symbol marks the
            // rows of the kind once they are in Seen.
            Image(systemName: kind.symbol)
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: MessageRowView.gutter)
                .accessibilityHidden(true)
            Text(kind.title)
                .font(Theme.Font.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            if let shownCount {
                Text("\(shownCount)")
                    .font(Theme.Font.meta)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .contentTransition(.numericText(value: Double(shownCount)))
                    .padding(.leading, 6)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(Theme.Palette.textTertiary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .opacity(isCollapsed || isHovered ? 1 : 0)
                .motion(Motion.quick, value: isHovered)
                .padding(.leading, 6)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}

/// The round check mark of a section. It fills for a moment: the rows leave right after the click, and it says why.
private struct MarkSectionButton: View {
    let title: String
    let isEnabled: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isDone = false

    private static let size: CGFloat = 17
    static let slack: CGFloat = 5

    var body: some View {
        Button {
            withMotion(Motion.confirm) { isDone = true }
            action()
        } label: {
            Image(systemName: "checkmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(isDone ? Theme.Palette.onZest : isHovered ? Theme.Palette.accentText : Theme.Palette.textTertiary)
                .frame(width: Self.size, height: Self.size)
                .background(Circle().fill(isDone ? Theme.Palette.zest : isHovered ? Theme.Palette.accentSoft : .clear))
                .overlay(Circle().strokeBorder(isDone ? Theme.Palette.zest : isHovered ? Theme.Palette.accentEdge : Theme.Palette.hairlineStrong, lineWidth: 1))
                .scaleEffect(isDone ? 1.12 : 1)
                .padding(Self.slack)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled || isDone ? 1 : 0.4)
        .onHover { isHovered = $0 && isEnabled }
        .motion(Motion.quick, value: isHovered)
        .help("Mark All in \(title) as Read")
        .accessibilityLabel("Mark All in \(title) as Read")
        // The section may stay: some of it was read before, or new mail has come.
        .task(id: isDone) {
            guard isDone, (try? await Task.sleep(for: .milliseconds(700))) != nil else { return }
            withMotion(Motion.quick) { isDone = false }
        }
    }
}

/// How the inbox is arranged, above it.
struct InboxModeBar: View {
    let session: MailSession

    @Namespace private var thumb

    private static let choices: [(mode: InboxState.Mode, title: String, help: String)] = [
        (.smart, "Smart", "People, Notifications and Newsletters apart"),
        (.newest, "Classic", "New mail, then what you have seen"),
    ]

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            HStack(spacing: 0) {
                ForEach(Self.choices, id: \.mode) { choice in segment(choice.mode, choice.title, choice.help) }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.field))
            .motion(Motion.standard, value: mode)
            .accessibilityRepresentation {
                Picker("Inbox Sections", selection: Binding { mode } set: { session.setInboxMode($0) }) {
                    ForEach(Self.choices, id: \.mode) { Text($0.title).tag($0.mode) }
                }
            }
            Spacer(minLength: 0)
            // With splits there is one at the end of their strip.
            if !session.isShowingSplits {
                PlainIconButton(systemImage: "rectangle.stack.badge.plus", help: "New Split…", tint: Theme.Palette.textTertiary) { session.newSplit() }
            }
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.bottom, Theme.Space.xs)
    }

    private var mode: InboxState.Mode { session.messageList.inbox.mode }

    private func segment(_ choice: InboxState.Mode, _ title: String, _ help: String) -> some View {
        let isSelected = choice == mode
        return Button { if !isSelected { session.setInboxMode(choice) } } label: {
            Text(title)
                .font(Theme.Font.smallMedium)
                .foregroundStyle(isSelected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .padding(.horizontal, Theme.Space.m)
                .frame(height: 22)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: Theme.Radius.small)
                            .fill(Theme.Palette.segment)
                            .shadow(color: Theme.Palette.shadow, radius: 1, y: 1)
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// What kind of mail a conversation is, for the menus of a row and of the reader.
struct CategoryMenu: View {
    let session: MailSession
    let row: MessageRow
    let classification: InboxClassification
    /// nil: the sender is the user, or has no address.
    let sender: EmailAddress?

    var body: some View {
        Menu("Move to Section") {
            choices(classification.category) { session.setCategory($0, of: [row.id]) }
            if classification.basis == .conversation {
                Divider()
                Button("Use Automatic Section") { session.setCategory(nil, of: [row.id]) }
            }
            if let sender {
                let chosen = session.category(ofSender: sender)
                Divider()
                Menu("Always for \(sender.email)") {
                    choices(chosen) { session.setCategory($0, ofSender: sender, from: row.id) }
                    if chosen != nil {
                        Divider()
                        Button("Use Automatic Section") { session.setCategory(nil, ofSender: sender, from: row.id) }
                    }
                }
            }
        }
    }

    private func choices(_ chosen: InboxCategory?, choose: @escaping (InboxCategory) -> Void) -> some View {
        ForEach(InboxCategory.allCases, id: \.self) { category in
            Toggle(category.title, systemImage: category.symbol, isOn: Binding { category == chosen } set: { _ in choose(category) })
        }
    }
}
