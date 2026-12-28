import SwiftUI
import ZestCore
import ZestStore

/// The Screener in place of the message list: everybody who has written for the first time, once, with what to do about them.
/// The reader shows the newest message of the chosen one.
struct ScreenerView: View {
    let session: MailSession
    @FocusState private var isFocused: Bool

    var body: some View {
        let waiting = session.screening.waiting
        VStack(spacing: 0) {
            HStack {
                Text("Screener")
                    .font(Theme.Font.settingsHeading)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.l)
            .frame(height: Theme.Layout.headerHeight)
            .background(WindowDragArea())
            if waiting.isEmpty {
                StateMessage(systemImage: "person.crop.circle.badge.checkmark", title: "Nobody Is Waiting",
                             message: "When someone writes to you for the first time, you decide here whether to let them in.")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            Text("They have written to you for the first time. Other devices still show their mail in Inbox.")
                                .font(Theme.Font.small)
                                .foregroundStyle(Theme.Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Theme.Space.l)
                                .padding(.bottom, Theme.Space.xs)
                            ForEach(waiting) { sender in
                                // Each sender is a decision of its own, and a band of its own.
                                ScreenedSenderRow(session: session, sender: sender, isSelected: session.selectedMessageID == sender.latest.id)
                                    .sectionSlice(top: true, bottom: true)
                                    .id(sender.latest.id)
                            }
                        }
                        .padding(.bottom, Theme.Space.s)
                    }
                    .scrollContentBackground(.hidden)
                    .onChange(of: session.selectedMessageID) { _, id in if let id { proxy.scrollTo(id) } }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.Palette.listBackground)
        .focusable(interactions: .edit)
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.downArrow, .upArrow, .escape], phases: [.down, .repeat]) { press in
            switch press.key {
            case .downArrow: session.selectAdjacentMessage(1)
            case .upArrow: session.selectAdjacentMessage(-1)
            default: session.closeMessage()
            }
            return .handled
        }
        .onAppear { isFocused = true }
    }
}

private struct ScreenedSenderRow: View {
    let session: MailSession
    let sender: ScreenedSender
    let isSelected: Bool

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            SenderAvatar(address: sender.sender, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(sender.sender.displayName)
                        .font(Theme.Font.rowSender)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: Theme.Space.xs)
                    Text(MailFormat.listDate(sender.latest.date))
                        .font(Theme.Font.meta)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .fixedSize()
                }
                // The name is whatever the sender has written; the address is what the decision is about.
                Text(sender.id)
                    .font(Theme.Font.small)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(sender.latest.subject.isEmpty ? "(No Subject)" : sender.latest.subject)
                    .font(Theme.Font.rowSubjectRead)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                if sender.messages.count > 1 {
                    Text("\(sender.messages.count) messages")
                        .font(Theme.Font.small)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                buttons.padding(.top, Theme.Space.xs + Theme.Space.xxs)
            }
        }
        .padding(Theme.Space.m)
        .background(RoundedRectangle(cornerRadius: MessageRowView.cornerRadius)
            .fill(isSelected ? Theme.Palette.accentSoft : isHovered ? Theme.Palette.hover : .clear)
            .pointerMotion(Motion.quick, value: isSelected))
        .padding(.horizontal, MessageRowView.inset)
        .padding(.vertical, Theme.Space.xs)
        .contentShape(Rectangle())
        .onTapGesture { session.openConversation(sender.latest.id) }
        .trackingHover($isHovered)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(sender.sender.displayName), \(sender.id)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var domain: SenderKey? { session.domainKey(sender.sender) }

    @ViewBuilder private var buttons: some View {
        if let key = SenderKey(address: sender.id) {
            HStack(spacing: Theme.Space.s) {
                Button("Allow") { allow(key) }
                    .buttonStyle(SubtleButtonStyle(tint: Theme.Palette.accentText))
                if sender.unsubscribe?.offer.method != nil {
                    Button("Unsubscribe & Block") { session.unsubscribeAndBlock(sender) }
                        .buttonStyle(SubtleButtonStyle())
                } else {
                    Button("Block") { session.block([key], cleaning: true) }
                        .buttonStyle(SubtleButtonStyle())
                }
                Menu {
                    if sender.unsubscribe?.offer.method != nil {
                        Button("Block Without Unsubscribing") { session.block([key], cleaning: true) }
                    }
                    if let domain {
                        Button("Allow Everyone at \(domain.title)") { allow(domain) }
                        Button("Block Everyone at \(domain.title)") { session.askToBlock([domain]) }
                    }
                    Button("Make VIP") { session.setVIP(sender.sender, true) }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(SubtleButtonStyle())
                .help("More")
                .accessibilityLabel("More")
            }
            .fixedSize()
        }
    }

    private func allow(_ key: SenderKey) { session.allowFromScreener(key) }
}

/// The entry at the top of the sidebar.
struct ScreenerSidebarRow: View {
    let session: MailSession

    var body: some View {
        let count = session.screening.waiting.count, isSelected = session.isShowingScreener
        Button { session.openScreener() } label: {
            HStack(spacing: 0) {
                Image(systemName: "person.crop.circle.badge.questionmark")
                    .font(Theme.Font.icon)
                    .foregroundStyle(isSelected ? Theme.Palette.zest : Theme.Palette.sidebarSecondary)
                    .frame(width: 16)
                    // In line with the icons of the mailboxes, past their triangles.
                    .padding(.leading, 14)
                    .padding(.trailing, 10)
                Text("Screener")
                    .font(Theme.Font.sidebarRow)
                    .fontWeight(isSelected ? .semibold : nil)
                    .foregroundStyle(isSelected ? Theme.Palette.sidebarTextStrong : Theme.Palette.sidebarText)
                Spacer(minLength: Theme.Space.s)
                if count > 0 {
                    Text("\(count)")
                        .font(Theme.Font.count)
                        .foregroundStyle(Theme.Palette.sidebarSecondary)
                        .contentTransition(.numericText(value: Double(count)))
                        .motion(Motion.standard, value: count)
                        .accessibilityLabel(count == 1 ? "1 sender waiting" : "\(count) senders waiting")
                }
            }
            .padding(.trailing, Theme.Space.s)
            .frame(height: 30)
        }
        .buttonStyle(FlatButtonStyle.sidebar(isChosen: isSelected))
        .help("People who have written to you for the first time")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
