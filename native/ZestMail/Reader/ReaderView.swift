import AppKit
import ZestCore
import ZestEngine
import ZestMime
import ZestStore
import SwiftUI

/// The reader: one flat sheet. A row of flat buttons at the top, the subject with its chips and the message
/// below, a floating reply dock at the bottom.
struct ReaderView: View {
    let model: AppModel
    let session: MailSession
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("layout.crmWidth") private var crmWidth = Theme.Layout.crmDefaultWidth

    var body: some View {
        let _ = PerfCount.note(.readerBody)
        GeometryReader { geometry in
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ReaderToolbar(session: session)
                    Hairline()
                    ReaderContent(model: model, session: session)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity)
                let hubspot = session.hubspot?.isPanelShown == true ? session.hubspot : nil
                if hubspot != nil || session.person.isShown {
                    // The message keeps its minimum width, the panel takes what is left.
                    let room = geometry.size.width - Theme.Layout.readerMinWidth - 1
                    let range = Theme.Layout.crmWidth.lowerBound...max(Theme.Layout.crmWidth.lowerBound, min(room, Theme.Layout.crmWidth.upperBound))
                    ColumnResizer(width: $crmWidth, range: range, isTrailing: true)
                    // A click on a card's HubSpot badge brings that message here.
                    let shown = session.conversation.focusedID.flatMap(session.conversation.reader(for:)) ?? session.reader
                    Group {
                        if let hubspot {
                            HubspotPanel(session: session, hubspot: hubspot, header: shown.header, content: shown.content)
                        } else {
                            PersonPanel(model: model, session: session, panel: session.person, header: shown.header)
                        }
                    }
                    .frame(width: min(max(crmWidth, range.lowerBound), range.upperBound))
                }
            }
            .onChange(of: geometry.size.width, initial: true) { _, width in
                let missing = max(0, Theme.Layout.readerMinWidth + 1 + Theme.Layout.crmWidth.lowerBound - width)
                session.hubspot?.missingWidth = missing
                session.person.missingWidth = missing
            }
        }
        .background(Theme.Palette.desk)
        .environment(\.mailSession, session)
        .background(ConversationWatch(session: session))
        .onChange(of: colorScheme, initial: true) { _, scheme in
            session.reader.darkMode = scheme == .dark
            session.conversation.darkMode = scheme == .dark
        }
        .onAppear { MessageWebView.prepare() }
    }
}

/// Tells HubSpot about the open conversation. Apart from the reader, which is not drawn again for this.
private struct ConversationWatch: View {
    let session: MailSession

    /// The cards that show whether they are in HubSpot; nil when the panel is hidden or not connected. The message in
    /// the panel is asked about by the panel.
    private var conversationToCheck: [ConversationMessage]? {
        guard let hubspot = session.hubspot, hubspot.isPanelShown, hubspot.status?.isReady == true,
              session.conversation.isConversation else { return nil }
        let inPanel = session.conversation.focusedID ?? session.conversation.openID
        return session.conversation.messages.filter { $0.id != inPanel }
    }

    /// Everyone in the open conversation: HubSpot is not shown for some of them.
    private var correspondents: [EmailAddress] {
        guard let header = session.reader.header else { return [] }
        let around = session.conversation.openID == header.id ? session.conversation.messages : []
        return header.row.from + header.row.to + header.cc + around.flatMap { $0.row.from + $0.row.to + $0.cc }
    }

    var body: some View {
        Color.clear
            .onChange(of: correspondents, initial: true) { _, people in session.hubspot?.conversationChanged(people) }
            .onChange(of: conversationToCheck, initial: true) { _, messages in session.hubspot?.check(messages ?? []) }
    }
}

/// What is under the toolbar: the open message, or why there is none.
private struct ReaderContent: View {
    let model: AppModel
    let session: MailSession

    var body: some View {
        let _ = PerfCount.note(.readerBody)
        let reader = session.reader
        if let problem = reader.problem {
            if let header = reader.header {
                MessageScroll(session: session, header: header, mailboxes: session.chips(for: header)) {
                    MessageCard(header: header) {
                        problemMessage(problem)
                            .frame(height: 220)
                    }
                }
            } else {
                problemMessage(problem)
            }
        } else if let header = reader.header {
            // One view for all messages, being loaded or ready: the sheet and the web view survive a change of message, so there is no
            // "spinner → empty → text" flicker, and nothing is made anew.
            OpenMessage(session: session, header: header.withoutReadMark)
        } else if session.hasSelection {
            SelectionSummary(model: model, session: session)
        } else {
            StateMessage(systemImage: "envelope", title: "No Message Selected",
                         message: "Choose a message from the list. Use ↑ and ↓ to move between messages.")
        }
    }

    private func problemMessage(_ problem: ReaderModel.Problem) -> some View {
        MessageProblem(problem: problem) { session.reader.retry() }
    }
}

/// Finds the chips of the message. The sidebar changes with every message that is read, the chips almost never.
private struct OpenMessage: View {
    let session: MailSession
    let header: ReaderModel.Header

    var body: some View { ActiveMessage(session: session, header: header, mailboxes: session.chips(for: header)) }
}

private extension MailSession {
    /// The message's containers for the chips under the subject. "All Mail" and "Flagged" are not
    /// shown: the first contains almost everything, and the flag in the header tells about the second.
    func chips(for header: ReaderModel.Header) -> [MailboxNode] {
        header.mailboxIDs.compactMap(sidebar.node(for:))
            .filter { $0.role != .all && $0.role != .flagged }
            // The set is unordered: system ones first, then alphabetically.
            .sorted { a, b in
                if (a.role == nil) != (b.role == nil) { return a.role != nil }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
            // A chip shows no counter, so it does not change with one.
            .map { node in
                var node = node
                node.unreadCount = 0; node.children = nil
                return node
            }
    }
}

/// Why a message is not shown, with "Try Again".
struct MessageProblem: View {
    let problem: ReaderModel.Problem
    let retry: () -> Void

    var body: some View {
        let (icon, title, message) = switch problem {
        case .offline:
            ("wifi.slash", "Message Not Downloaded",
             "This message isn’t downloaded yet, and you’re offline. Connect to the internet and try again.")
        case .damaged:
            ("exclamationmark.triangle", "Damaged Message", "This message is damaged and can’t be displayed.")
        case let .database(text), let .other(text):
            ("exclamationmark.triangle", "Couldn’t Open Message", text)
        }
        return StateMessage(systemImage: icon, title: title, message: message, actionTitle: "Try Again", action: retry)
    }
}

// MARK: - Metrics

/// Sizes of the reader that Theme has no tokens for.
enum ReaderMetrics {
    /// The widest the message column and the reply dock get.
    static let columnWidth: CGFloat = 700
    /// A flat toolbar button.
    static let tool: CGFloat = 30
    static let toolRadius: CGFloat = 7
    static let avatar: CGFloat = 36
    /// The horizontal padding the mail renderer puts inside the web view (DocumentBuilder: `padding: 16px 20px`).
    static let webInset: CGFloat = 20
    /// Whether the last header that was laid out had room for little.
    @MainActor static var isHeaderNarrow = true
    static let topAnchor = "reader-top", openAnchor = "reader-open"
}

// MARK: - Action bar

/// Finds what the buttons show. The list and the sidebar change much more often than the buttons do.
private struct ReaderToolbar: View {
    let session: MailSession

    var body: some View { ToolbarButtons(session: session, state: ToolbarState(session)) }
}

/// Everything that the buttons depend on.
private struct ToolbarState: Equatable {
    /// The message whose marks the icons show.
    var subject: MessageID?
    /// With several conversations chosen no message is open, and the buttons are about all of them.
    var hasMessage: Bool
    var isFlagged, isUnread: Bool
    var canRestore, isJunk, canArchive, canTrash, canDeletePermanently, canMarkJunk, canMove, canLabel: Bool
    var hasLabels: Bool
    /// The open panel has its own button to close it, in the same corner of the window.
    var offersPerson, offersHubspot: Bool

    @MainActor init(_ session: MailSession) {
        let header = session.reader.header, hasSelection = session.hasSelection
        let actions = header.map { RowActions(session: session, header: $0) } ?? RowActions(session: session)
        subject = hasSelection ? nil : header?.id
        hasMessage = header != nil || hasSelection
        // The buttons act on the whole conversation.
        if hasSelection {
            let marks = session.marks
            isFlagged = !marks.hasUnflagged; isUnread = marks.hasUnread
        } else {
            let row = header.map { session.listedRow($0.row) }
            isFlagged = row?.isFlagged == true; isUnread = row?.isRead == false
        }
        canRestore = actions.canRestore; isJunk = actions.isJunk; canArchive = actions.canArchive; canTrash = actions.canTrash
        canDeletePermanently = actions.canDeletePermanently; canMarkJunk = actions.canMarkJunk
        canMove = actions.canMove; canLabel = actions.canLabel
        hasLabels = session.capabilities.customLabels
        offersPerson = !session.person.isShown && session.hubspot?.isPanelShown != true
        offersHubspot = !session.person.isShown && session.hubspot.map { $0.isOffered && !$0.isPanelShown } == true
    }
}

private struct ToolbarButtons: View {
    let session: MailSession
    let state: ToolbarState

    var body: some View {
        let _ = PerfCount.note(.toolbarBody)
        // In the narrowest column the labels are left to the L key and the menu, then HubSpot to its own key.
        ViewThatFits(in: .horizontal) {
            bar(hasLabels: true, hasHubspot: true)
            bar(hasLabels: false, hasHubspot: true)
            bar(hasLabels: false, hasHubspot: false)
        }
        .frame(height: Theme.Layout.headerHeight)
        .background(WindowDragArea())
    }

    private func bar(hasLabels: Bool, hasHubspot: Bool) -> some View {
        let actions = state, hasMessage = state.hasMessage, hasLabels = hasLabels && state.hasLabels
        let isFlagged = state.isFlagged, isUnread = state.isUnread, subject = state.subject
        return HStack(spacing: Theme.Space.xxs) {
            ToolButton(systemImage: "xmark", help: ActionHint.text("Close", key: "Esc"),
                       isEnabled: hasMessage) { session.closeMessage() }
                .keyboardShortcut(.cancelAction)
            ToolSplit()
            if actions.canRestore {
                ToolButton(systemImage: "tray.and.arrow.down",
                           help: actions.isJunk ? ActionHint.text("Not Spam", key: "!") : "Move to Inbox", isEnabled: hasMessage) {
                    act { actions.isJunk ? session.toggleJunkSelected() : session.restoreSelected() }
                }
            } else {
                ToolButton(systemImage: "archivebox", help: ActionHint.text("Archive", key: "E"),
                           isEnabled: hasMessage && actions.canArchive) {
                    act { session.archiveSelected() }
                }
                .keyboardShortcut("e", modifiers: [])
            }
            if actions.canTrash || actions.canDeletePermanently {
                ToolButton(systemImage: "trash", help: ActionHint.text(actions.canTrash ? "Move to Trash" : "Delete Permanently…", key: "#"),
                           isEnabled: hasMessage) {
                    act { session.trashSelected() }
                }
                .keyboardShortcut("#", modifiers: [])
            }
            if actions.canMarkJunk {
                ToolButton(systemImage: "xmark.bin", help: ActionHint.text("Mark as Spam", key: "!"), isEnabled: hasMessage) {
                    act { session.toggleJunkSelected() }
                }
            }
            ToolSplit()
            ToolButton(systemImage: isFlagged ? "flag.fill" : "flag",
                       help: ActionHint.text(isFlagged ? "Unflag" : "Flag", key: "S"),
                       isEnabled: hasMessage, isActive: isFlagged, activeTint: Theme.Palette.flag, subject: subject) {
                act { session.toggleFlaggedSelected() }
            }
            .keyboardShortcut("s", modifiers: [])
            ToolButton(systemImage: isUnread ? "envelope.open" : "envelope.badge",
                       help: ActionHint.text(isUnread ? "Mark as Read" : "Mark as Unread", key: "U"),
                       isEnabled: hasMessage, subject: subject) {
                act { session.toggleReadSelected() }
            }
            .keyboardShortcut("u", modifiers: [])
            LaterButton(session: session, isEnabled: hasMessage)
            ToolButton(systemImage: "folder", help: ActionHint.text("Move to…", key: "V"), isEnabled: hasMessage && actions.canMove) {
                act { session.pickMailboxForSelected(.move) }
            }
            .mailboxPicker(session, at: .toolbar, kinds: hasLabels ? [.move] : [.move, .labels])
            if hasLabels {
                ToolButton(systemImage: "tag", help: ActionHint.text("Labels…", key: "L"), isEnabled: hasMessage && actions.canLabel) {
                    act { session.pickMailboxForSelected(.labels) }
                }
                .mailboxPicker(session, at: .toolbar, kinds: [.labels])
            }
            MoreMenu(session: session, reader: session.reader)
            Spacer(minLength: 0)
            if hasHubspot, state.offersPerson {
                ToolButton(systemImage: "person.crop.circle", help: ActionHint.text("Show Person", key: "⇧P"),
                           tint: Theme.Palette.textTertiary) { session.person.toggle() }
            }
            if hasHubspot, state.offersHubspot {
                ToolButton(systemImage: HubspotModel.icon, help: ActionHint.text("Show HubSpot", key: "⇧H"),
                           tint: Theme.Palette.textTertiary) { session.hubspot?.toggle() }
            }
        }
        .padding(.horizontal, 10)
    }

    /// The actions take their messages from the model at the moment of the press, not from `header`: `keyboardShortcut`
    /// may keep a closure from the previous state of the view, and the E key would archive the previous message.
    /// The keys are plain letters: typed in a text field (search), they are not a command.
    private func act(_ action: () -> Void) {
        let isTyping = NSApp.currentEvent?.type == .keyDown && NSApp.keyWindow?.firstResponder is NSText
        if session.hasTarget, !isTyping { action() }
    }
}

/// Snooze; for the user's own message, a reminder if nobody replies.
private struct LaterButton: View {
    let session: MailSession
    let isEnabled: Bool

    var body: some View {
        let canSnooze = isEnabled && session.canSnoozeSelected, canRemind = isEnabled && session.canRemindSelected
        let reminds = !canSnooze && canRemind
        ToolButton(systemImage: reminds ? "bell" : "clock", help: ActionHint.text(reminds ? "Remind If No Reply" : "Snooze", key: "H"),
                   isEnabled: canSnooze || canRemind) { session.pickLaterForSelected() }
            .laterPicker(session, at: .toolbar)
    }
}

/// A flat toolbar button: no circle and no border, a hover fill only.
///
/// Drawn again only when it looks different, so the action must not depend on anything but the session and `subject`.
private struct ToolButton: View, Equatable {
    let systemImage: String
    let help: String
    var isEnabled = true
    /// The active state (the message is flagged): the icon has the `activeTint` color.
    var isActive = false
    var tint: Color = Theme.Palette.textSecondary
    var activeTint: Color = Theme.Palette.accent
    /// The message whose state the icon shows. While it is the same one, a new icon is an answer to an action and takes its place
    /// with a small movement; another message brings its own icon at once.
    var subject: MessageID?
    let action: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.systemImage == b.systemImage && a.help == b.help && a.isEnabled == b.isEnabled && a.isActive == b.isActive
            && a.tint == b.tint && a.activeTint == b.activeTint && a.subject == b.subject
    }

    var body: some View {
        Button(action: action) {
            ToolIcon(systemImage: systemImage)
                .contentTransition(.symbolEffect(.replace, options: .speed(1.8)))
                .motion(Motion.confirm, value: systemImage)
                .id(subject)
        }
        .buttonStyle(FlatButtonStyle(radius: ReaderMetrics.toolRadius, text: isActive ? activeTint : tint,
                                     litText: isActive ? activeTint : Theme.Palette.textPrimary))
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The face of a flat toolbar button, shared with the "…" menu.
private struct ToolIcon: View {
    let systemImage: String

    var body: some View {
        Group {
            // The HubSpot toggle shows the real mark, not a symbol.
            if systemImage == HubspotModel.icon {
                HubspotMark(size: 16)
            } else {
                Image(systemName: systemImage).font(Theme.Font.icon)
            }
        }
        .frame(width: ReaderMetrics.tool, height: ReaderMetrics.tool)
    }
}

/// A thin divider between groups of toolbar buttons.
private struct ToolSplit: View {
    var body: some View {
        Hairline(color: Theme.Palette.hairlineStrong, vertical: true)
            .frame(height: 18)
            .padding(.horizontal, Theme.Space.xs)
    }
}

/// The "…" menu as the same kind of flat button.
private struct MoreMenu: View {
    let session: MailSession
    let reader: ReaderModel
    @State private var isHovered = false

    var body: some View {
        let isEnabled = reader.header != nil
        Menu {
            MoreMenuItems(session: session, reader: reader)
        } label: {
            ToolIcon(systemImage: "ellipsis")
                .foregroundStyle(isHovered && isEnabled ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .background(RoundedRectangle(cornerRadius: ReaderMetrics.toolRadius).fill(isHovered && isEnabled ? Theme.Palette.hover : .clear))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .trackingHover($isHovered)
        .help("More")
        .accessibilityLabel("More")
    }
}

/// Apart from the button, which is there all the time and does not depend on them.
private struct MoreMenuItems: View {
    let session: MailSession
    @Bindable var reader: ReaderModel

    var body: some View {
        switch session.eventCommand {
        case .available: Button("Create Event…") { session.createEvent() }
        case .hasInvitation: EmptyView()
        case let .unavailable(reason): Button("Create Event…") {}.disabled(true).help(reason)
        }
        if session.canRemindSelected, let id = reader.header?.id {
            Button("Remind If No Reply…") { session.pickLater(.remind, for: [id], at: .toolbar) }
        }
        if let sender = reader.remoteImagesSender, !reader.showsAllRemoteImages {
            Toggle("Always Show Images from \(sender)", isOn: $reader.alwaysShowsImagesFromSender)
        }
        if let row = reader.currentRow { PriorityMenu(session: session, row: row) }
        if reader.unsubscribe.isUnsubscribed { Button("Offer to Unsubscribe Again") { reader.unsubscribe.offerAgain() } }
        Divider()
        DocumentMenuItems(session: session)
    }
}

// MARK: - Message

/// The scrollable column, centred and limited in width: the subject with its chips, then the message. In a
/// conversation the column starts at the open message, so the subject stays above it.
///
/// The open message is on the screen from the first frame and does not move. The messages around it join when they have been drawn.
private struct MessageScroll<Card: View>: View {
    let session: MailSession
    let header: ReaderModel.Header
    let mailboxes: [MailboxNode]
    @ViewBuilder let card: () -> Card

    var body: some View {
        let conversation = session.conversation, isConversation = conversation.isConversation
        VStack(spacing: 0) {
            if isConversation {
                SubjectBlock(header: header, mailboxes: mailboxes, isCompact: true)
                    .modifier(MessageColumn())
                    .frame(height: Theme.Layout.secondBarHeight)
                Hairline()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !isConversation {
                            SubjectBlock(header: header, mailboxes: mailboxes)
                                .padding(.bottom, 14 + Theme.Space.s)
                                // In line with the text inside the cards.
                                .padding(.horizontal, Theme.Space.m)
                        }
                        if conversation.hasCards, !conversation.earlier.isEmpty {
                            VStack(alignment: .leading, spacing: Theme.Space.s) {
                                if conversation.hiddenCount > 0 {
                                    EarlierButton(count: conversation.hiddenCount) { withMotion(Motion.layout) { conversation.showEarlier() } }
                                }
                                ConversationCards(session: session, messages: conversation.visibleEarlier)
                            }
                            .padding(.bottom, Theme.Space.s)
                            .fixedSize(horizontal: false, vertical: true)
                            // Until they are drawn they take no place: every new height would move the open message.
                            .frame(height: conversation.isSettled ? nil : 0, alignment: .bottom)
                            .fadesIn(when: conversation.isSettled)
                        }
                        ZStack(alignment: .top) {
                            // With a short message and little below it the column could not be scrolled far enough for the message to
                            // start at the top: its place would depend on the heights of the cards above, which come later.
                            if !conversation.earlier.isEmpty {
                                Color.clear.frame(width: 0).containerRelativeFrame(.vertical)
                            }
                            VStack(alignment: .leading, spacing: Theme.Space.s) {
                                card()
                                if conversation.hasCards, !conversation.later.isEmpty {
                                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                                        ConversationCards(session: session, messages: conversation.later)
                                    }
                                    .fadesIn(when: conversation.isSettled)
                                }
                            }
                            // Some air between the card and the edge.
                            .padding(.top, Theme.Space.s)
                            // Room for the floating reply dock.
                            .padding(.bottom, 96)
                        }
                        .id(ReaderMetrics.openAnchor)
                    }
                    .modifier(MessageColumn())
                    .padding(.top, isConversation ? Theme.Space.m : Theme.Space.xxl)
                    .id(ReaderMetrics.topAnchor)
                    // Bodies that come late push the open message down.
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                        if conversation.isPinned { scroll(proxy) }
                    }
                }
                .scrollContentBackground(.hidden)
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting || phase == .tracking { conversation.unpin() }
                }
                .onChange(of: header.id) { scroll(proxy) }
            }
        }
        .background(Theme.Palette.desk)
        .background(ColumnLayout(conversation: conversation))
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        proxy.scrollTo(session.conversation.earlier.isEmpty ? ReaderMetrics.topAnchor : ReaderMetrics.openAnchor, anchor: .top)
    }
}

/// Lets the conversation finish the layout of its column at once. When something above the open message changes its height, the
/// scroll view moves first and what is in it a pass later. If the screen is updated between the two, the message is thrown away
/// for a frame.
private struct ColumnLayout: NSViewRepresentable {
    let conversation: ConversationModel

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        conversation.layoutNow = { [weak view] in
            // The first pass finds the new height and scrolls, the second one moves the messages.
            for _ in 0..<2 { view?.window?.contentView?.layoutSubtreeIfNeeded() }
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private struct MessageColumn: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: ReaderMetrics.columnWidth)
            .padding(.horizontal, Theme.Space.m)
            .frame(maxWidth: .infinity)
    }
}

/// The oldest messages of a long thread are one line, not a pile of cards.
private struct EarlierButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Show \(count) earlier \(count == 1 ? "message" : "messages")", systemImage: "chevron.up")
                .font(Theme.Font.smallMedium)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
        }
        .buttonStyle(FlatButtonStyle(radius: Theme.Radius.medium, text: Theme.Palette.textSecondary))
    }
}

/// The open message, both while loading and when ready, among the other messages of its thread. The header is
/// visible at once, the body appears when the web view has finished drawing exactly this message.
private struct ActiveMessage: View {
    let session: MailSession
    let header: ReaderModel.Header
    let mailboxes: [MailboxNode]

    var body: some View {
        MessageScroll(session: session, header: header, mailboxes: mailboxes) {
            MessageCard(header: header) {
                MessageBody(reader: session.reader, header: header, content: session.reader.content)
            }
        }
        .overlay(alignment: .bottom) {
            ReplyDock(isDraft: header.row.isDraft, firstName: Self.firstName(of: header.row.from.first))
                .frame(maxWidth: ReaderMetrics.columnWidth)
                .padding(.horizontal, Theme.Space.m)
                .padding(.top, Theme.Space.xxl)
                .padding(.bottom, 18)
                .frame(maxWidth: .infinity)
                // The text fades out under the dock instead of being cut by it.
                .background(
                    LinearGradient(stops: [.init(color: Theme.Palette.desk, location: 0.42),
                                           .init(color: Theme.Palette.desk.opacity(0), location: 1)],
                                   startPoint: .bottom, endPoint: .top)
                        .allowsHitTesting(false))
        }
    }

    /// The first word of the sender's name for "Reply to …"; nothing when there is only an address.
    private static func firstName(of address: EmailAddress?) -> String? {
        guard let address, address.name?.isEmpty == false else { return nil }
        return address.displayName.split(separator: " ").first.map(String.init)
    }
}

/// The content of a message: the notice about images, the text, the previous messages under a button, the attachments.
struct MessageBody: View {
    let reader: ReaderModel
    let header: ReaderModel.Header
    let content: ReaderModel.Content?

    @Environment(\.mailSession) private var session

    private var hasBlockedImages: Bool {
        guard let content, !content.remoteImagesAllowed else { return false }
        return content.rendered.blockedRemoteImages || reader.showsQuote && content.quote?.blockedRemoteImages == true
    }

    /// Not in Junk: an answer would tell the sender that somebody reads the address.
    private var showsUnsubscribe: Bool { reader.unsubscribe.method != nil && !isIn(.junk) }

    /// A card or a bar stands between the header and the text.
    private var hasBarAbove: Bool {
        showsUnsubscribe && session != nil || hasBlockedImages || reader.invitation.invitation != nil
    }

    /// The mailing list and the hidden images. While nothing is asked about the list, the two share one bar.
    @ViewBuilder private var notices: some View {
        let unsubscribe = showsUnsubscribe ? session.map { session in
            UnsubscribeBar(model: reader.unsubscribe, archive: isIn(.inbox) ? { session.archive([header.id]) } : nil)
        } : nil
        let images = hasBlockedImages ? RemoteImagesBar(sender: reader.remoteImagesSender, showOnce: { reader.allowRemoteImages() },
                                                        showAlways: { reader.alwaysShowsImagesFromSender = true }) : nil
        if let unsubscribe, let images, reader.unsubscribe.step == .start {
            NoticeBar {
                unsubscribe.label(isShort: true)
                images.label(isShort: true)
            } buttons: {
                unsubscribe.buttons
                images.buttons
            }
            .id(header.id)
            .padding(.top, Theme.Space.s)
        } else {
            if let unsubscribe {
                unsubscribe
                    .id(header.id)
                    .padding(.top, Theme.Space.s)
            }
            if let images {
                images.padding(.top, Theme.Space.s)
            }
        }
    }

    private func isIn(_ role: MailboxRole) -> Bool {
        header.mailboxIDs.contains { session?.sidebar.node(for: $0)?.role == role }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let invitation = reader.invitation.invitation, let session, let state = reader.invitation.state(isOwn: { session.isOwn($0) }) {
                // Every message has a card of its own: only what is done on it moves.
                InvitationCard(model: reader.invitation, invitation: invitation, state: state, hasKeys: reader === session.reader)
                    .id(header.id)
                    .padding(.top, Theme.Space.m)
            }
            notices
            MessagePage(id: header.id, rendered: content?.rendered, allowRemoteImages: content?.remoteImagesAllowed ?? false,
                        placeholder: header.row.preview) { session?.conversation.wasDrawn(header.id) }
                // A message with a background of its own would touch the bar above it. A page on paper keeps its own gap.
                .padding(.top, hasBarAbove && content?.rendered.isOnPaper != true ? Theme.Space.s : 0)
            if let content, let quote = content.quote {
                // The button stays where it was pressed: the history opens under it.
                QuoteButton(isShown: reader.showsQuote) {
                    session?.conversation.unpin()
                    withMotion(Motion.layout) { reader.showsQuote.toggle() }
                }
                .padding(.bottom, Theme.Space.s)
                if reader.showsQuote {
                    MessagePage(id: header.id, rendered: quote, allowRemoteImages: content.remoteImagesAllowed)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Theme.Palette.hairlineStrong).frame(width: 2).offset(x: -Theme.Space.s)
                        }
                }
            }
            if let content, !content.attachments.isEmpty {
                AttachmentStrip(attachments: content.attachments)
                    .id(header.id)
                    .padding(.top, Theme.Space.s)
            }
        }
    }
}

/// Prepared HTML as tall as its content.
private struct MessagePage: View, Equatable {
    let id: MessageID
    let rendered: RenderedMessage?
    let allowRemoteImages: Bool
    /// The beginning of the text, shown instead of it if the wait is noticeable.
    var placeholder = ""
    var onDrawn: () -> Void = {}

    @Environment(\.mailSession) private var session
    @State private var height: CGFloat?
    /// The HTML the web view really shows now.
    @State private var displayedHTML: String?
    @State private var isWaiting = false

    private var isReady: Bool { rendered != nil && displayedHTML == rendered?.html }
    private var isOnPaper: Bool { rendered?.isOnPaper == true }
    private var lastHeight: CGFloat? { rendered.flatMap { PageHeights.shared[id, $0.html] } }
    /// Until the new message is drawn, the height it had last time, or that of the previous one: the sheet does not jump.
    private var shownHeight: CGFloat { max((isReady ? height : lastHeight ?? height) ?? 100, 40) }
    /// The page itself does not get the height of the previous message: some messages take all the height there is.
    private var pageHeight: CGFloat { isReady || rendered == nil ? shownHeight : max(lastHeight ?? 100, 40) }

    /// `onDrawn` is about the same message as `id`.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.rendered == b.rendered && a.allowRemoteImages == b.allowRemoteImages && a.placeholder == b.placeholder
    }

    var body: some View {
        let _ = PerfCount.note(.pageBody)
        ZStack(alignment: .topLeading) {
            MessageWebView(message: id, html: rendered?.html, allowRemoteImages: allowRemoteImages, openMailLink: { session?.compose($0) }) { new, html in
                // A page the user has just unfolded grows to its height. Anything later (a wider window, pictures) is not an answer to a click.
                let isUnfolding = displayedHTML == nil && session?.conversation.isPinned == false
                if height.map({ abs(new - $0) >= 1 }) ?? true {
                    if isUnfolding { withMotion(Motion.layout) { height = new } } else { height = new }
                }
                if displayedHTML != html { displayedHTML = html }
                PageHeights.shared[id, html] = new
                if html == rendered?.html { onDrawn() }
            }
            .frame(height: pageHeight)
            // The page has its whole height from the start and is uncovered: it is not laid out again for every frame.
            .transaction { $0.animation = nil }
            .fadesIn(when: isReady)
            if !isReady && isWaiting {
                Text(placeholder)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .padding(.horizontal, ReaderMetrics.webInset)
                    .padding(.vertical, Theme.Space.l)
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .frame(height: shownHeight, alignment: .top)
        // The renderer pads the text itself: shift the web view so that the text starts at the edge of the card's
        // content. White paper in the dark theme is a sheet of its own inside the card.
        .clipShape(RoundedRectangle(cornerRadius: isOnPaper ? Theme.Radius.small : 0))
        .geometryGroup()
        .padding(.horizontal, isOnPaper ? -Theme.Space.xs : -ReaderMetrics.webInset)
        .padding(.vertical, isOnPaper ? Theme.Space.s : 0)
        // A message from the database is drawn before the placeholder would appear.
        .task(id: Waiting(message: id, isReady: isReady)) {
            isWaiting = false
            // Two messages may have the same text: then the page is already on the screen, and the web view has nothing to report.
            guard !isReady else { return onDrawn() }
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { withMotion(Motion.standard) { isWaiting = true } }
        }
    }

    private struct Waiting: Equatable {
        var message: MessageID
        var isReady: Bool
    }
}

/// The heights messages had when they were last on the screen.
@MainActor
private final class PageHeights {
    static let shared = PageHeights()
    private struct Key: Hashable { var id: MessageID; var length: Int }
    private var heights: [Key: CGFloat] = [:]

    subscript(id: MessageID, html: String) -> CGFloat? {
        get { heights[Key(id: id, length: html.utf8.count)] }
        set {
            if heights.count > 1000 { heights = [:] }
            heights[Key(id: id, length: html.utf8.count)] = newValue
        }
    }
}

/// Shows and hides the previous messages quoted at the end of this one.
private struct QuoteButton: View {
    let isShown: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                // One word at a time: the two over each other cannot be read.
                Text(isShown ? "Hide history" : "Show history").contentTransition(.identity)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(isShown ? 180 : 0))
            }
            .font(Theme.Font.smallMedium)
            .frame(height: 22)
        }
        .buttonStyle(TextButtonStyle())
        .help(isShown ? "Hide the quoted messages" : "Show the messages quoted below this one")
    }
}

/// The subject in large type, the message's containers as chips under it.
private struct SubjectBlock: View {
    let header: ReaderModel.Header
    let mailboxes: [MailboxNode]
    /// One line, so that a conversation keeps the height.
    var isCompact = false

    var body: some View {
        let layout = isCompact ? AnyLayout(HStackLayout(spacing: Theme.Space.m)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 11))
        layout {
            Text(header.row.subject.isEmpty ? "(No Subject)" : header.row.subject)
                .font(isCompact ? Theme.Font.conversationTitle : Theme.Font.readerTitle)
                .tracking(isCompact ? -0.2 : -0.45)
                .lineLimit(isCompact ? 1 : nil)
                .help(isCompact ? header.row.subject : "")
                .foregroundStyle(Theme.Palette.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: isCompact ? .infinity : nil, alignment: .leading)
            if !mailboxes.isEmpty {
                HStack(spacing: 6) {
                    ForEach(mailboxes.prefix(3)) { node in
                        MailboxChip(node: node)
                    }
                    if mailboxes.count > 3 {
                        Text("+\(mailboxes.count - 3)")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MailboxChip: View {
    let node: MailboxNode

    var body: some View {
        HStack(spacing: 6) {
            if node.role == nil, node.kind == .labels {
                // A label is known by its colour.
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(node.tint)
                    .frame(width: 7, height: 7)
            } else {
                Image(systemName: node.systemImage)
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            Text(node.title)
                .font(Theme.Font.meta)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, Theme.Space.s)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(Theme.Palette.field))
    }
}

/// The open message: the header and the content.
private struct MessageCard<Content: View>: View {
    let header: ReaderModel.Header
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The details opened in one message are not open in the next one.
            MessageHeaderView(header: header)
                .id(header.id)
                .transition(.identity)
                .perfHeader(header.id)
            content()
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.bottom, Theme.Space.m)
        .modifier(CardChrome())
    }
}

/// The message header: sender, "to …" (expands to the full To/Cc), date.
struct MessageHeaderView: View, Equatable {
    let header: ReaderModel.Header
    /// Only for a card that can be folded back into one line.
    var onCollapse: (@MainActor () -> Void)?
    /// The message whose details are open: the next one in the same view starts without them.
    @State private var expandedID: MessageID?
    /// Beside the HubSpot panel there's room only for the name and a short date. The rest is in the details. A new header starts as
    /// the last one was, until its width is known: one that did not fit would push the whole column aside for a moment.
    @State private var isNarrow = ReaderMetrics.isHeaderNarrow
    @Environment(\.mailSession) private var session

    private var sender: EmailAddress? { header.row.from.first }
    private var isExpanded: Bool { expandedID == header.id }

    /// `onCollapse` is about the same message as `header`.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.header.withoutReadMark == b.header.withoutReadMark && (a.onCollapse == nil) == (b.onCollapse == nil)
    }

    var body: some View {
        let _ = PerfCount.note(.headerBody)
        HStack(alignment: .top, spacing: Theme.Space.m) {
            PersonLink(address: sender) { SenderAvatar(address: sender) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                    PersonLink(address: sender) {
                        Text(isNarrow && session?.isOwn(sender) == true ? "You" : sender?.displayName ?? "Unknown Sender")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .lineLimit(1)
                    }
                    if !isNarrow, let sender, sender.name?.isEmpty == false {
                        Text(sender.email)
                            .font(Theme.Font.rowPreview)
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    // The flag of this message comes and goes with a small movement. The next message has a mark of its own.
                    ZStack {
                        if header.row.isFlagged {
                            Image(systemName: "flag.fill")
                                .font(Theme.Font.smallIcon)
                                .foregroundStyle(Theme.Palette.flag)
                                .accessibilityLabel("Flagged")
                                .transition(.mark)
                        }
                    }
                    .motion(Motion.confirm, value: header.row.isFlagged)
                    .id(header.id)
                    // Without the flag there is no space for it either.
                    .padding(.leading, header.row.isFlagged ? 0 : -Theme.Space.s)
                }
                if !header.row.to.isEmpty || !header.cc.isEmpty {
                    Button {
                        withMotion(Motion.standard) { expandedID = isExpanded ? nil : header.id }
                    } label: {
                        HStack(spacing: 3) {
                            Text(recipientsSummary)
                                .font(Theme.Font.rowPreview)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                                .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        }
                    }
                    .buttonStyle(TextButtonStyle(litText: Theme.Palette.textSecondary))
                    .help(isExpanded ? "Hide details" : "Show all recipients")
                }
                if isExpanded {
                    VStack(alignment: .leading, spacing: 2) {
                        if let sender { AddressLine(label: "From", addresses: [sender]) }
                        if !header.row.to.isEmpty { AddressLine(label: "To", addresses: header.row.to) }
                        if !header.cc.isEmpty { AddressLine(label: "Cc", addresses: header.cc) }
                    }
                    .padding(.top, Theme.Space.xs)
                    .transition(.reveal)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: Theme.Space.s)
            HStack(spacing: Theme.Space.xs) {
                if let session { HubspotBadge(session: session, id: header.id) }
                Text(isNarrow ? MailFormat.listDate(header.row.date) : MailFormat.readerDate(header.row.date))
                    .font(Theme.Font.small.monospacedDigit())
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
                    .help(MailFormat.fullDate(header.row.date))
                    .padding(.trailing, Theme.Space.xs)
                if !header.row.isDraft {
                    ToolButton(systemImage: "arrowshape.turn.up.left",
                               help: ActionHint.text("Reply", key: onCollapse == nil ? "R" : nil), subject: header.id) { session?.reply(.reply, to: header.id) }
                }
                // Without the button a click on the header does the same.
                if let onCollapse, !isNarrow {
                    ToolButton(systemImage: "chevron.up", help: "Collapse", subject: header.id) { onCollapse() }
                }
            }
            .fixedSize()
            // Centred on the avatar, whatever the height of the expanded details.
            .frame(height: ReaderMetrics.avatar)
        }
        .padding(.top, Theme.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .gesture(TapGesture().onEnded { onCollapse?() }, isEnabled: onCollapse != nil)
        .onGeometryChange(for: Bool.self) { $0.size.width < 440 } action: {
            isNarrow = $0
            ReaderMetrics.isHeaderNarrow = $0
        }
    }

    private var recipientsSummary: String {
        var text = header.row.to.isEmpty ? "" : "to \(MailFormat.addresses(header.row.to))"
        if !header.cc.isEmpty {
            text += (text.isEmpty ? "" : "  ") + "cc \(MailFormat.addresses(header.cc))"
        }
        return text
    }
}

private struct AddressLine: View {
    let label: String
    let addresses: [EmailAddress]

    @Environment(\.mailSession) private var session

    var body: some View {
        // Links, so that a long list still wraps as one text. The link is the place in the list.
        (Text("\(label)  ").foregroundStyle(Theme.Palette.textTertiary) + Text(list))
            .font(Theme.Font.small)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.openURL, OpenURLAction { url in
                if let index = Int(url.lastPathComponent), addresses.indices.contains(index) { session?.person.open(addresses[index]) }
                return .handled
            })
    }

    private var list: AttributedString {
        var list = AttributedString()
        for (index, address) in addresses.enumerated() {
            if index > 0 { list += AttributedString(", ") }
            var text = AttributedString(MailFormat.fullAddress(address))
            if session?.isOwn(address) != true { text.link = URL(string: "person:///\(index)") }
            list += text
        }
        list.foregroundColor = Theme.Palette.textSecondary
        return list
    }
}

/// A click shows the person beside the message. The user's own address is not a link.
private struct PersonLink<Label: View>: View {
    let address: EmailAddress?
    @ViewBuilder let label: Label
    @Environment(\.mailSession) private var session

    var body: some View {
        if let address, !address.email.isEmpty, let session, !session.isOwn(address) {
            Button { session.person.open(address) } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .help("Show \(address.displayName)")
                .accessibilityLabel("Show \(address.displayName)")
        } else {
            label
        }
    }
}

struct SenderAvatar: View {
    let address: EmailAddress?
    var size: CGFloat = ReaderMetrics.avatar

    var body: some View {
        let tint = Theme.avatarTint(forName: address?.email ?? "")
        Circle()
            .fill(tint.fill)
            .frame(width: size, height: size)
            .overlay {
                Text(initials)
                    .font(.system(size: size * 0.35, weight: .semibold))
                    .foregroundStyle(tint.text)
            }
            .accessibilityHidden(true)
    }

    /// The first letters of the first two words of the name.
    private var initials: String {
        let letters = (address?.displayName ?? "").split { !$0.isLetter && !$0.isNumber }.prefix(2).compactMap(\.first)
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }
}

/// A notice above the text of a message: what it says on the left, what can be done about it on the right.
struct NoticeBar<Label: View, Buttons: View>: View {
    @ViewBuilder let label: Label
    @ViewBuilder let buttons: Buttons

    var body: some View {
        // One line when it fits; in a narrow reader the buttons go under the text, nothing is cut.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.s) {
                labels.fixedSize()
                Spacer(minLength: Theme.Space.s)
                actions
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                labels
                actions
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, Theme.Space.m)
        // The buttons stand as far from the edge as from the top and the bottom.
        .padding([.trailing, .vertical], Theme.Space.xs)
        .frame(minHeight: 32)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.sectionBar))
    }

    private var labels: some View { HStack(spacing: Theme.Space.l) { label } }
    private var actions: some View { HStack(spacing: Theme.Space.s) { buttons } }
}

/// The "remote images are hidden" notice above the message body.
private struct RemoteImagesBar: View {
    let sender: String?
    let showOnce: () -> Void
    let showAlways: () -> Void

    var body: some View {
        NoticeBar { label() } buttons: { buttons }
    }

    /// `isShort`: next to another notice in the same bar.
    func label(isShort: Bool = false) -> some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: "eye.slash")
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.textTertiary)
            Text(isShort ? "Images hidden" : "Remote images are hidden")
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(1)
                .fixedSize()
        }
        .help("Remote images are hidden to protect your privacy.")
    }

    var buttons: some View {
        HStack(spacing: Theme.Space.s) {
            if let sender {
                Button("Always from Sender", action: showAlways)
                    .buttonStyle(SubtleButtonStyle())
                    .fixedSize()
                    .help("Always show images from \(sender)")
            }
            Button("Show Images", action: showOnce)
                .buttonStyle(SubtleButtonStyle(tint: Theme.Palette.accentText))
                .fixedSize()
        }
    }
}

extension EnvironmentValues {
    @Entry fileprivate var mailSession: MailSession?
}

// MARK: - Reply dock

/// The floating bar at the bottom: "Reply to <name>", then "Reply all" and "Forward"; "Edit Draft" for a draft.
private struct ReplyDock: View {
    let isDraft: Bool
    /// The sender's first name; without it the bar says just "Reply".
    let firstName: String?
    @Environment(\.mailSession) private var session

    var body: some View {
        // Beside the HubSpot panel the titles do not fit: the two side buttons keep only their icons.
        ViewThatFits(in: .horizontal) {
            row(showsTitles: true)
            row(showsTitles: false)
        }
        .padding(.horizontal, 6)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.Palette.control))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
        .shadow(color: Theme.Palette.shadow, radius: 12, y: 6)
    }

    private func row(showsTitles: Bool) -> some View {
        HStack(spacing: Theme.Space.xs) {
            if isDraft {
                DockMainButton(title: "Edit Draft", systemImage: "square.and.pencil",
                               help: ActionHint.text("Edit Draft", key: "R"), label: "Edit Draft") {
                    session?.reply(.reply)
                }
            } else {
                DockMainButton(title: firstName.map { "Reply to \($0)" } ?? "Reply",
                               systemImage: "arrowshape.turn.up.left",
                               help: ActionHint.text("Reply", key: session?.replyKey(for: .reply)), label: "Reply") {
                    session?.reply(.reply)
                }
                Hairline(color: Theme.Palette.hairlineStrong, vertical: true)
                    .frame(height: 18)
                    .padding(.horizontal, Theme.Space.xs)
                DockButton(title: "Reply all", systemImage: "arrowshape.turn.up.left.2", showsTitle: showsTitles,
                           help: ActionHint.text("Reply All", key: session?.replyKey(for: .replyAll)), label: "Reply All") {
                    session?.reply(.replyAll)
                }
                DockButton(title: "Forward", systemImage: "arrowshape.turn.up.right", showsTitle: showsTitles,
                           help: ActionHint.text("Forward", key: "F"), label: "Forward") {
                    session?.reply(.forward)
                }
            }
        }
    }
}

/// The wide left part of the dock: it looks like a place to type, and starts a reply.
private struct DockMainButton: View {
    let title: String
    let systemImage: String
    let help: String
    let label: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(Theme.Font.icon)
                    .foregroundStyle(Theme.Palette.textTertiary)
                Text(title)
                    .font(Theme.Font.body)
                    .foregroundStyle(isHovered ? Theme.Palette.textSecondary : Theme.Palette.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Space.s)
                Text("R")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(width: 18, height: 18)
                    .overlay(RoundedRectangle(cornerRadius: Theme.Space.xs)
                        .strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Theme.Space.s)
            .frame(height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        .help(help)
        .accessibilityLabel(label)
    }
}

/// A flat text and icon button of the dock.
private struct DockButton: View {
    let title: String
    let systemImage: String
    let showsTitle: Bool
    let help: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(Theme.Font.icon)
                if showsTitle {
                    Text(title)
                        .font(Theme.Font.bodyMedium)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
        }
        .buttonStyle(FlatButtonStyle(radius: 9, text: Theme.Palette.textSecondary, litText: Theme.Palette.textPrimary))
        .help(help)
        .accessibilityLabel(label)
    }
}
