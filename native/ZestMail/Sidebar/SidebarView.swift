import ZestCore
import ZestStore
import SwiftUI

/// The sidebar: dark in both themes. The account at the top and the switch between mail and the calendar. For mail,
/// the Inbox of every mailbox (they switch between mailboxes), then the other containers of the mailbox on the screen;
/// for the calendar, see `CalendarSidebar`.
struct SidebarView: View {
    let model: AppModel
    @Bindable var session: MailSession

    var body: some View {
        let sidebar = session.sidebar
        VStack(spacing: 0) {
            // The strip under the traffic lights: only for dragging the window. It is as tall as the top bars of
            // the other columns.
            WindowDragArea()
                .frame(height: Theme.Layout.headerHeight)
            AccountBlock(model: model, session: session)
                .padding(.horizontal, Theme.Space.s)
                .padding(.top, Theme.Space.xxs)
                .padding(.bottom, Theme.Space.s)
            SectionSwitch(model: model)
                .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                .padding(.bottom, Theme.Space.s)

            if model.section == .calendar, let calendar = model.calendar {
                CalendarSidebar(model: model, calendar: calendar)
                CalendarStatusLine(calendar: calendar)
            } else {
                mailboxes(sidebar)
                SyncStatusLine(session: session)
            }
        }
        .environment(\.colorScheme, .dark)
        // Outside the forced dark scheme: the graphite has its own value in each theme of the app.
        .background(Theme.Palette.sidebarBackground)
    }

    private func mailboxes(_ sidebar: SidebarModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                // With one mailbox there is nothing to switch: its Inbox is an ordinary row.
                let hasSwitcher = model.sessions.count > 1
                let roleNodes = sidebar.roleNodes.filter { !hasSwitcher || $0.role != .inbox }
                if session.screening.policy.isScreening { ScreenerSidebarRow(session: session) }
                if hasSwitcher {
                    InboxSection(model: model, inbox: sidebar.roleNodes.first { $0.role == .inbox }?.id)
                        .padding(.top, Theme.Space.xs)
                }
                if !roleNodes.isEmpty {
                    // One account: the mailboxes need no title, they are the whole top of the sidebar.
                    if hasSwitcher {
                        SectionLabel(title: "Mailboxes")
                            .padding(.top, Theme.Space.xs)
                    }
                    // What is planned stands next to Inbox: it is about to return there.
                    let inbox = roleNodes.prefix { $0.role == .inbox }
                    ForEach(inbox) { row($0, depth: 0) }
                    if let snoozed = sidebar.snoozedNode { row(snoozed, depth: 0) }
                    ForEach([SchedulePlace.scheduled, .reminders].filter(session.isShown), id: \.self) { placeRow($0) }
                    ForEach(roleNodes.dropFirst(inbox.count)) { row($0, depth: 0) }
                }
                if !sidebar.userNodes.isEmpty || (session.capabilities.managesMailboxes && sidebar.state == .loaded) {
                    // The section title depends only on the backend's capabilities, not on the provider.
                    SectionLabel(title: "\(session.mailboxWord)s", addTitle: "New \(session.mailboxWord)…",
                                 add: session.capabilities.managesMailboxes ? { session.askForNewMailbox() } : nil)
                        .padding(.top, Theme.Space.s)
                    ForEach(visibleUserRows, id: \.node.id) { item in
                        row(item.node, depth: item.depth).transition(.reveal)
                    }
                }
            }
            .padding(.horizontal, Theme.Space.s)
            .padding(.bottom, Theme.Space.l)
        }
        .scrollIndicators(.never)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { session.drag.visibleArea = $0 }
        .overlay { overlay(sidebar) }
    }

    /// The custom container tree flattened into a list of visible rows.
    private var visibleUserRows: [(node: MailboxNode, depth: Int)] {
        let expanded = session.sidebar.expanded
        var rows: [(node: MailboxNode, depth: Int)] = []
        func walk(_ nodes: [MailboxNode], depth: Int) {
            for node in nodes {
                rows.append((node, depth))
                if let children = node.children, expanded.contains(node.id) {
                    walk(children, depth: depth + 1)
                }
            }
        }
        walk(session.sidebar.userNodes, depth: 0)
        return rows
    }

    private func placeRow(_ place: SchedulePlace) -> some View {
        // Not a mailbox, so the identifier is never used.
        SidebarRow(node: MailboxNode(id: MailboxID(rawValue: -1), title: place.title, role: nil, kind: .folders,
                                     unreadCount: session.schedule.items(in: place).count, symbol: place.systemImage),
                   depth: 0, isSelected: session.place == place, isExpanded: false, countLabel: "waiting",
                   select: { session.show(place) }, toggle: {})
    }

    private func row(_ node: MailboxNode, depth: Int) -> some View {
        let sidebar = session.sidebar
        return SidebarRow(node: node, depth: depth,
                   isSelected: session.selectedMailboxID == node.id,
                   isExpanded: sidebar.expanded.contains(node.id),
                   select: {
                       // Choosing a container ends the search even if this container is already selected.
                       session.search.clear()
                       session.selectedMailboxID = node.id
                   },
                   toggle: {
                       withMotion(Motion.layout) {
                           if sidebar.expanded.remove(node.id) == nil { sidebar.expanded.insert(node.id) }
                       }
                   })
            .dropTarget(node.id, session: session)
            .modifier(DropTargetMotion(drag: session.drag, mailbox: node.id))
            .contextMenu {
                if session.canEmpty(node) {
                    Button("Empty \(node.title)…") { session.askToEmpty(node) }.disabled(session.emptying.contains(node.id))
                }
                if session.canManage(node) {
                    let word = session.mailboxWord
                    Button("New \(word)…") { session.askForNewMailbox() }
                    Button("New \(word) Inside “\(node.title)”…") { session.askForNewMailbox(in: node) }
                    Divider()
                    Button("Rename…") { session.askToRename(node) }
                    Button("Delete…", role: .destructive) { session.askToDelete(node) }
                }
            }
    }

    @ViewBuilder
    private func overlay(_ sidebar: SidebarModel) -> some View {
        switch sidebar.state {
        case .loading:
            // The first launch failed (for example, without a network): there is nothing to show, offer to try
            // again.
            if let error = session.status.lastError, !session.status.isSyncing {
                failure(error)
            } else {
                ProgressView().controlSize(.small)
            }
        case let .failed(message):
            failure(message)
        case .loaded:
            EmptyView()
        }
    }

    private func failure(_ message: String) -> some View {
        VStack(spacing: Theme.Space.s) {
            Text("Couldn’t Load Mailboxes")
                .font(Theme.Font.bodyMedium)
                .foregroundStyle(Theme.Palette.sidebarTextStrong)
            Text(message)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.sidebarSecondary)
                .multilineTextAlignment(.center)
            Button("Try Again") {
                session.sidebar.start()
                session.refresh()
            }
            .buttonStyle(.plain)
            .font(Theme.Font.smallMedium)
            .foregroundStyle(Theme.Palette.accent)
        }
        .padding(Theme.Space.l)
    }
}

/// The border around the row that would take the dragged messages fades from row to row. A modifier of its own, so that the pointer
/// on its way redraws the borders and not the whole sidebar.
private struct DropTargetMotion: ViewModifier {
    let drag: MailDrag
    let mailbox: MailboxID?

    func body(content: Content) -> some View {
        content.motion(Motion.quick, value: mailbox != nil && drag.target == mailbox)
    }
}

/// Sizes of the design that have no token in Theme.
private enum Metrics {
    static let rowHeight: CGFloat = 30
    static let rowRadius: CGFloat = 7
    static let avatarSize: CGFloat = 26
    static let avatarRadius: CGFloat = 7
    /// The column of the icon or of the label's dot.
    static let iconWidth: CGFloat = 16
    static let iconGap: CGFloat = 10
    static let disclosureWidth: CGFloat = 14
}

private struct SectionLabel: View {
    let title: String
    var addTitle = ""
    /// nil: nothing can be added here.
    var add: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            Text(title)
                .font(Theme.Font.sidebarSection)
                .foregroundStyle(Theme.Palette.sidebarSecondary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let add {
                Button(action: add) {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(FlatButtonStyle(radius: 5, text: Theme.Palette.sidebarSecondary, litText: Theme.Palette.sidebarTextStrong,
                                             hover: Theme.Palette.sidebarHover, pressed: Theme.Palette.sidebarSelected))
                .help(addTitle)
                .accessibilityLabel(addTitle)
                // The title stays as tall as without the button.
                .padding(.vertical, -4)
            }
        }
        .padding(.leading, Theme.Space.s + Theme.Space.xxs)
        .padding(.trailing, Theme.Space.xs)
        .padding(.top, Theme.Space.m)
        .padding(.bottom, Theme.Space.xs + Theme.Space.xxs)
    }
}

/// The Inbox of every mailbox: a click shows that mailbox.
private struct InboxSection: View {
    let model: AppModel
    /// The Inbox of the mailbox on the screen: messages can be dragged there.
    let inbox: MailboxID?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            header
            if !model.isInboxSectionCollapsed {
                ForEach(model.sessions) { session in
                    InboxRow(name: session.name, unread: model.unread(in: session), needsSignIn: session.needsSignIn,
                             isSelected: session === model.session && session.selectedMailboxRole == .inbox,
                             isActive: session === model.session) { model.showInbox(of: session) }
                        .contextMenu { AccountActions(model: model, session: session) }
                        .dropTarget(session === model.session ? inbox : nil, session: session)
                        .modifier(DropTargetMotion(drag: session.drag, mailbox: session === model.session ? inbox : nil))
                        .transition(.reveal)
                }
            }
        }
    }

    private var header: some View {
        let isCollapsed = model.isInboxSectionCollapsed
        return Button { withMotion(Motion.layout) { model.isInboxSectionCollapsed.toggle() } } label: {
            HStack(spacing: 0) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .foregroundStyle(Theme.Palette.sidebarSecondary)
                    .frame(width: Metrics.disclosureWidth)
                Image(systemName: "tray")
                    .font(Theme.Font.icon)
                    .foregroundStyle(Theme.Palette.sidebarSecondary)
                    .frame(width: Metrics.iconWidth)
                    .padding(.trailing, Metrics.iconGap)
                Text("Inbox")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.Palette.sidebarTextStrong)
                Spacer(minLength: Theme.Space.s)
                // Folded rows must not hide that there is new mail.
                if isCollapsed {
                    UnreadCount(count: model.sessions.reduce(0) { $0 + model.unread(in: $1) }, isInbox: true)
                }
            }
            .padding(.trailing, Theme.Space.s)
            .frame(height: Metrics.rowHeight)
        }
        .buttonStyle(FlatButtonStyle.sidebar(radius: Metrics.rowRadius))
        .accessibilityLabel("Inbox")
        .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
        .accessibilityAddTraits(.isHeader)
    }
}

/// One mailbox in the "Inbox" section.
private struct InboxRow: View {
    let name: MailboxName
    let unread: Int
    let needsSignIn: Bool
    let isSelected: Bool
    /// The mailbox is on the screen, maybe with another container open.
    let isActive: Bool
    let select: () -> Void

    var body: some View {
        // A button, unlike a tap gesture, also works with the first click into an inactive window.
        Button(action: select) {
            HStack(spacing: 6) {
                Text(name.email)
                    .font(Theme.Font.sidebarRow)
                    .fontWeight(isActive ? .semibold : nil)
                    .foregroundStyle(isActive ? Theme.Palette.sidebarTextStrong : Theme.Palette.sidebarText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                if let suffix = name.suffix { ProviderSuffix(text: suffix) }
                Spacer(minLength: 0)
                if needsSignIn {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(Theme.Font.smallIcon)
                        .foregroundStyle(Theme.Palette.flag)
                        .accessibilityLabel("Sign in again")
                }
                UnreadCount(count: unread, isInbox: true)
                    .fixedSize()
            }
            // Under the title of the section, past its triangle and icon.
            .padding(.leading, Metrics.disclosureWidth + Metrics.iconWidth + Metrics.iconGap)
            .padding(.trailing, Theme.Space.s)
            .frame(height: Metrics.rowHeight)
        }
        .buttonStyle(FlatButtonStyle.sidebar(radius: Metrics.rowRadius, isChosen: isSelected))
        .help(needsSignIn ? "\(name.text) — sign in again" : name.text)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The provider after an address that another mailbox has too. Never shortened: it is the only difference.
private struct ProviderSuffix: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .regular))
            .foregroundStyle(Theme.Palette.sidebarSecondary)
            .lineLimit(1)
            .fixedSize()
    }
}

/// A counter at the end of a row: a plain muted number; new mail in Inbox is a lime pill.
private struct UnreadCount: View {
    let count: Int
    var isInbox = false
    var label = "unread"

    var body: some View {
        // The stack stays when the number goes, so that it can fade out.
        ZStack {
            if count > 0 { number.transition(.opacity.combined(with: .scale(scale: 0.7))) }
        }
        .motion(Motion.standard, value: count)
    }

    /// The digits that change roll over.
    private var number: some View {
        Group {
            if isInbox {
                Text("\(count)")
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .foregroundStyle(Theme.Palette.onZest)
                    .padding(.horizontal, 6)
                    .frame(minWidth: 20, minHeight: 18, maxHeight: 18)
                    .background(Capsule().fill(Theme.Palette.zest))
                    .accessibilityLabel("\(count) unread")
            } else {
                Text("\(count)")
                    .font(Theme.Font.count)
                    .foregroundStyle(Theme.Palette.sidebarSecondary)
                    .accessibilityLabel("\(count) \(label)")
            }
        }
        .contentTransition(.numericText(value: Double(count)))
    }
}

/// The account on the screen: photo or letter, address, the number of unread messages in Inbox. A click opens a menu of our
/// own drawing (`AccountPopover`): it adds an account and holds the actions of this one.
private struct AccountBlock: View {
    let model: AppModel
    let session: MailSession

    @State private var isOpen = false

    var body: some View {
        let email = session.email, unread = model.unread(in: session)
        Button { isOpen.toggle() } label: {
            HStack(spacing: 9) {
                if let photo = session.senders.photo {
                    Image(nsImage: photo)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: Metrics.avatarSize, height: Metrics.avatarSize)
                        .clipShape(RoundedRectangle(cornerRadius: Metrics.avatarRadius))
                        .accessibilityHidden(true)
                } else {
                    // Lime as text is fine here: the rail is dark in both themes.
                    Text(email.first.map { String($0).uppercased() } ?? "?")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(Theme.Palette.zest)
                        .frame(width: Metrics.avatarSize, height: Metrics.avatarSize)
                        .background(RoundedRectangle(cornerRadius: Metrics.avatarRadius)
                            .fill(Theme.Palette.zest.opacity(0.22)))
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(email)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.Palette.sidebarTextStrong)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                            .truncationMode(.tail)
                        if let suffix = session.name.suffix { ProviderSuffix(text: suffix) }
                    }
                    Text(session.needsSignIn ? "Sign in again" : unread == 0 ? "All caught up" : "\(unread) unread")
                        .font(.system(size: 11, weight: .regular))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(unread)))
                        .motion(Motion.standard, value: unread)
                        .lineLimit(1)
                        .foregroundStyle(session.needsSignIn ? Theme.Palette.flag : Theme.Palette.sidebarSecondary)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.Palette.sidebarSecondary)
            }
            .padding(.horizontal, Theme.Space.s)
            .padding(.vertical, 6)
        }
        .buttonStyle(FlatButtonStyle.sidebar(radius: Theme.Radius.medium, isLit: isOpen))
        .help("Account")
        .popover(isPresented: $isOpen, arrowEdge: .bottom) { AccountPopover(model: model, isOpen: $isOpen) }
    }
}

private struct SidebarRow: View {
    let node: MailboxNode
    let depth: Int
    let isSelected: Bool
    let isExpanded: Bool
    /// What the number at the end counts.
    var countLabel = "unread"
    let select: () -> Void
    let toggle: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 0) {
            // The level indent and the disclosure triangle (for leaves, an empty space of the same width).
            Color.clear.frame(width: CGFloat(depth) * 14)
            Group {
                if node.children != nil {
                    Button(action: toggle) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .foregroundStyle(Theme.Palette.sidebarSecondary)
                            .frame(width: Metrics.disclosureWidth, height: Metrics.rowHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
                } else {
                    Color.clear.frame(width: Metrics.disclosureWidth)
                }
            }
            marker
                .frame(width: Metrics.iconWidth)
                .padding(.trailing, Metrics.iconGap)
            Text(node.title)
                .font(Theme.Font.sidebarRow)
                .fontWeight(isSelected ? .semibold : nil)
                .foregroundStyle(isSelected ? Theme.Palette.sidebarTextStrong : Theme.Palette.sidebarText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Theme.Space.s)
            UnreadCount(count: node.unreadCount, isInbox: node.role == .inbox, label: countLabel)
        }
        .padding(.trailing, Theme.Space.s)
        .frame(height: Metrics.rowHeight)
        .background(RoundedRectangle(cornerRadius: Metrics.rowRadius).fill(background).pointerMotion(Motion.quick, value: isSelected))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .trackingHover($isHovered)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Select", select)
    }

    /// A label has a small square of its own colour; everything else has an icon, muted, lime when selected.
    @ViewBuilder
    private var marker: some View {
        if node.role == nil, node.kind == .labels, node.symbol == nil {
            RoundedRectangle(cornerRadius: 3)
                .fill(Theme.tint(forName: node.title))
                .frame(width: 8, height: 8)
        } else {
            Image(systemName: node.systemImage)
                .font(Theme.Font.icon)
                .foregroundStyle(isSelected ? Theme.Palette.zest : Theme.Palette.sidebarSecondary)
                .pointerMotion(Motion.quick, value: isSelected)
        }
    }

    private var background: Color {
        if isSelected { return Theme.Palette.sidebarSelected }
        return isHovered ? Theme.Palette.sidebarHover : .clear
    }
}
