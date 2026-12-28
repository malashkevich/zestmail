import SwiftUI
import ZestCore
import ZestStore

/// The subscriptions window (⌥⌘4): the mailing lists and bulk senders of the mailbox on the screen, as a table.
struct SubscriptionsView: View {
    static let windowID = "subscriptions"
    static let size = CGSize(width: 960, height: 620)

    let model: AppModel

    var body: some View {
        Group {
            if let session = model.session {
                SubscriptionsTable(model: model, session: session, lists: session.subscriptions)
                    .id(session.accountID)
            } else {
                StateMessage(systemImage: "newspaper", title: "No subscriptions yet", message: "Sign in to a mailbox to see its mailing lists.")
            }
        }
        .background(Theme.Palette.card)
        .ignoresSafeArea()
        .frame(minWidth: 780, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        .tint(Theme.Palette.accent)
        .navigationTitle("Subscriptions")
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }
}

private enum Column {
    static let mark: CGFloat = 18
    static let number: CGFloat = 62
    static let date: CGFloat = 92
    static let actions: CGFloat = 138
}

private struct SubscriptionsTable: View {
    let model: AppModel
    let session: MailSession
    @Bindable var lists: SubscriptionsModel

    @FocusState private var isFiltering: Bool

    var body: some View {
        let shown = lists.shown, chosen = lists.chosen
        VStack(spacing: 0) {
            titleBar
            Hairline()
            if lists.lists == nil {
                Color.clear
            } else if shown.isEmpty {
                empty
            } else {
                header(shown, chosen)
                Hairline()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { list in
                            SubscriptionRow(lists: lists, list: list, isMarked: chosen.contains { $0.id == list.id }) { show(list) }
                            Hairline()
                        }
                    }
                }
            }
            Hairline()
            CoverageLine(session: session, coverage: lists.coverage)
        }
        .onAppear { lists.start() }
        .onDisappear { lists.stop() }
        .overlay(alignment: .bottom) {
            VStack(spacing: Theme.Space.s) {
                if let notice = session.notice {
                    NoticeBanner(text: notice)
                        .id(notice)
                        .transition(.banner(from: .bottom))
                }
                if let toast = session.actionToast {
                    ActionToast(state: toast) { session.undoLastAction() }
                        .id(toast.id)
                        .transition(.banner(from: .bottom))
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.bottom, 40)
            .motion(Motion.standard, value: session.actionToast)
            .motion(Motion.standard, value: session.notice)
        }
        .background {
            // The main window has ⌘Z of its own. In the field it belongs to the text.
            Button("Undo") { session.undoLastAction() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(isFiltering || session.lastUndoTitle == nil)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    private var titleBar: some View {
        HStack(spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Subscriptions").font(Theme.Font.columnTitle).foregroundStyle(Theme.Palette.textPrimary)
                if model.sessions.count > 1 {
                    Text(session.name.text).font(Theme.Font.caption).foregroundStyle(Theme.Palette.textTertiary)
                }
            }
            Spacer()
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.Palette.textTertiary)
                TextField("Filter", text: $lists.filter, prompt: Text("Filter by name or address").foregroundStyle(Theme.Palette.textTertiary))
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .focused($isFiltering)
                    .onKeyPress(.escape) { lists.filter = ""; return .handled }
            }
            .padding(.horizontal, 9)
            .fieldChrome(isFocused: isFiltering)
            .frame(width: 260)
        }
        // Clears the traffic lights.
        .padding(.leading, 84)
        .padding(.trailing, Theme.Space.l)
        .frame(height: Theme.Layout.headerHeight)
        .background(WindowDragArea())
    }

    /// The names of the columns, or what to do with the marked lists.
    private func header(_ shown: [MailSubscription], _ chosen: [MailSubscription]) -> some View {
        HStack(spacing: Theme.Space.m) {
            MarkButton(isMarked: chosen.count == shown.count, isPartial: !chosen.isEmpty, help: chosen.isEmpty ? "Select All" : "Select None") {
                lists.markAll(chosen.isEmpty)
            }
            if chosen.isEmpty {
                Text("Sender").font(Theme.Font.sectionTitle).foregroundStyle(Theme.Palette.textTertiary)
                Spacer(minLength: 0)
                heading("30 days", .recent, width: Column.number, help: "Messages in the last 30 days")
                heading("Total", .total, width: Column.number, help: "All messages on this Mac, except in Trash and Spam")
                heading("Unread", .unread, width: Column.number, help: "Unread messages")
                heading("Last", .last, width: Column.date, help: "When the last message came")
                Color.clear.frame(width: Column.actions, height: 1)
            } else {
                Text("\(chosen.count) selected").font(Theme.Font.smallMedium).foregroundStyle(Theme.Palette.textPrimary)
                Spacer(minLength: 0)
                let leaving = chosen.filter(lists.canUnsubscribe)
                Button("Unsubscribe") { lists.unsubscribe(from: leaving) }
                    .buttonStyle(SubtleButtonStyle(tint: Theme.Palette.accentText))
                    .disabled(leaving.isEmpty)
                Button("Unsubscribe and Delete All") { lists.unsubscribe(from: leaving, thenDelete: true) }
                    .buttonStyle(SubtleButtonStyle())
                    .disabled(leaving.isEmpty)
                Button("Archive All") { lists.archiveAll(chosen) }
                    .buttonStyle(SubtleButtonStyle())
                    .disabled(chosen.allSatisfy { $0.inboxCount == 0 })
                Button("Delete All") { lists.deleteAll(chosen) }
                    .buttonStyle(SubtleButtonStyle(tint: Theme.Palette.danger))
            }
        }
        .padding(.horizontal, Theme.Space.l)
        .frame(height: 40)
        .background(Theme.Palette.sectionBar)
    }

    private func heading(_ title: String, _ sort: SubscriptionsModel.Sort, width: CGFloat, help: String) -> some View {
        Button { lists.sort(by: sort) } label: {
            HStack(spacing: 3) {
                if lists.sort == sort { Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)) }
                Text(title)
            }
            .font(Theme.Font.sectionTitle)
            .frame(width: width, alignment: .trailing)
        }
        .buttonStyle(TextButtonStyle(text: lists.sort == sort ? Theme.Palette.textPrimary : Theme.Palette.textTertiary))
        .help(help)
        .accessibilityLabel("Sort by \(title)")
        .accessibilityAddTraits(lists.sort == sort ? .isSelected : [])
    }

    @ViewBuilder private var empty: some View {
        if !lists.filter.isEmpty {
            StateMessage(systemImage: "magnifyingglass", title: "Nothing found")
        } else {
            StateMessage(systemImage: "newspaper", title: "No subscriptions",
                         message: lists.coverage.isComplete ? "There is no mail from mailing lists on this Mac." : "None found so far.")
        }
    }

    private func show(_ list: MailSubscription) {
        Task {
            let senders = (try? await session.store.senders(ofList: list.id, account: session.accountID).fetch()) ?? [list.sender]
            // A discussion list has hundreds of authors, and a query that long helps nobody.
            model.search("from:" + senders.prefix(8).map(\.email).joined(separator: ","), in: session)
        }
    }
}

/// What the numbers above cover, and whether older mail is still being looked through.
private struct CoverageLine: View {
    let session: MailSession
    let coverage: ListCoverage

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            if !coverage.isComplete, session.capabilities.listHeaderBatch > 0, session.status.connection == .online { ProgressView().controlSize(.mini) }
            Text(text).font(Theme.Font.small).foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.l)
        .frame(height: 32)
        .background(Theme.Palette.sectionBar)
        .help("Older messages that are only on the server are not counted, and “All” does not include them.")
    }

    private var text: String {
        let total = coverage.total.formatted()
        if coverage.isComplete { return "Counts cover the \(total) messages loaded on this Mac." }
        let examined = coverage.examined.formatted()
        if session.capabilities.listHeaderBatch == 0 { return "Only downloaded messages can be checked: \(examined) of \(total)." }
        return session.status.connection == .online ? "Looking for mailing lists in older mail: \(examined) of \(total) messages checked."
            : "\(examined) of \(total) messages checked. The rest needs a connection."
    }
}

private struct MarkButton: View {
    let isMarked: Bool
    var isPartial = false
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isMarked ? "checkmark.square.fill" : isPartial ? "minus.square.fill" : "square")
                .font(.system(size: 14))
                .foregroundStyle(isMarked || isPartial ? Theme.Palette.accent : Theme.Palette.textTertiary)
                .motion(Motion.quick, value: isMarked || isPartial)
                .frame(width: Column.mark, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isMarked ? .isSelected : [])
    }
}

private struct SubscriptionRow: View {
    let lists: SubscriptionsModel
    let list: MailSubscription
    let isMarked: Bool
    let show: () -> Void

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.m) {
                MarkButton(isMarked: isMarked, help: "Select \(list.sender.displayName)") { lists.toggle(list) }
                SenderAvatar(address: list.sender, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(list.sender.displayName).font(Theme.Font.bodyMedium).foregroundStyle(Theme.Palette.textPrimary)
                    HStack(spacing: 5) {
                        if let state { Text(state.text).foregroundStyle(state.color).fixedSize(); Text("·") }
                        Text(address).truncationMode(.middle)
                    }
                    .font(Theme.Font.small)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .help(state?.help ?? address)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                number(list.recentCount)
                number(list.messageCount)
                number(list.unreadCount)
                Text(MailFormat.listDate(list.lastDate))
                    .font(Theme.Font.meta)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
                    .frame(width: Column.date, alignment: .trailing)
                    .help(MailFormat.fullDate(list.lastDate))
                actions.frame(width: Column.actions, alignment: .trailing)
            }
            if let step = lists.steps[list.id], step != .working { stepLine(step) }
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, Theme.Space.s + Theme.Space.xxs)
        .background {
            Rectangle()
                .fill(isMarked ? Theme.Palette.accentSoft.opacity(0.5) : isHovered ? Theme.Palette.hover : .clear)
                .motion(Motion.quick, value: isMarked)
        }
        .contentShape(Rectangle())
        .trackingHover($isHovered)
        .contextMenu { menu }
    }

    /// The list itself when it is not the sender.
    private var address: String {
        list.id == list.sender.email.lowercased() ? list.sender.email : "\(list.sender.email) · \(list.id)"
    }

    private var state: (text: String, color: Color, help: String)? {
        if lists.isBlocked(list) { return ("Blocked", Theme.Palette.danger, "New mail from this sender skips Inbox.") }
        func day(_ date: Date) -> String { date.formatted(.dateTime.day().month(.abbreviated).year()) }
        if let done = list.unsubscribed {
            let since = list.countSinceUnsubscribed
            return since == 0 ? ("Unsubscribed \(day(done.date))", Theme.Palette.accentText, "You unsubscribed on \(MailFormat.fullDate(done.date)).")
                : ("Unsubscribed \(day(done.date)), \(since) since", Theme.Palette.flagText, "Messages keep coming after you unsubscribed.")
        }
        if let failure = list.failure {
            return ("Unsubscribe failed \(day(failure.date))", Theme.Palette.danger, failure.message)
        }
        return list.latestOffering == nil ? ("No unsubscribe link", Theme.Palette.textTertiary, "The sender offers no way to unsubscribe.") : nil
    }

    private func number(_ count: Int) -> some View {
        Text(count.formatted())
            .font(Theme.Font.body.monospacedDigit())
            .foregroundStyle(count == 0 ? Theme.Palette.textTertiary : Theme.Palette.textPrimary)
            .frame(width: Column.number, alignment: .trailing)
    }

    private var actions: some View {
        HStack(spacing: Theme.Space.xs) {
            if lists.steps[list.id] == .working {
                ProgressView().controlSize(.mini).padding(.trailing, Theme.Space.s)
            } else if lists.canUnsubscribe(from: list), lists.steps[list.id] == nil {
                Button("Unsubscribe") { lists.unsubscribe(from: [list]) }
                    .buttonStyle(SubtleButtonStyle(tint: Theme.Palette.accentText))
                    .fixedSize()
            }
            Menu { menu } label: {
                Image(systemName: "ellipsis")
                    .font(Theme.Font.icon)
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.button).buttonStyle(FlatButtonStyle(text: Theme.Palette.textSecondary)).menuIndicator(.hidden).fixedSize()
            .help("More")
            .accessibilityLabel("More")
        }
    }

    @ViewBuilder private var menu: some View {
        Button("Show Messages", action: show)
        Divider()
        if lists.canUnsubscribe(from: list) {
            Button("Unsubscribe") { lists.unsubscribe(from: [list]) }
            Button("Unsubscribe and Delete All") { lists.unsubscribe(from: [list], thenDelete: true) }
            Divider()
        }
        Button("Archive All") { lists.archiveAll([list]) }.disabled(list.inboxCount == 0)
        Button("Delete All") { lists.deleteAll([list]) }
        if let block = lists.blockSender {
            Divider()
            Button(lists.isBlocked(list) ? "Unblock Sender" : "Block Sender") { block(list) }
        }
    }

    private func stepLine(_ step: SubscriptionsModel.Step) -> some View {
        HStack(spacing: Theme.Space.s) {
            Text(text(step))
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            switch step {
            case .working: EmptyView()
            case let .asking(isMail, _):
                button("Cancel") { lists.dismiss(list) }
                button(isMail ? "Send Message" : "Send Request", isMain: true) { lists.confirm(list) }
            case .onPage:
                button("Not Now") { lists.dismiss(list) }
                button("I’ve Unsubscribed", isMain: true) { lists.confirmPage(list) }
            case let .failed(_, page):
                button("Cancel") { lists.dismiss(list) }
                if let page { button("Open Page") { lists.goToPage(list, page) } }
                button("Try Again", isMain: true) { lists.unsubscribe(from: [list], thenDelete: lists.willDelete(list)) }
            }
        }
        .padding(.leading, Theme.Space.m)
        .padding(.trailing, Theme.Space.s)
        .padding(.vertical, Theme.Space.s)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.sectionBar))
        .padding(.leading, Column.mark + Theme.Space.m)
    }

    private func text(_ step: SubscriptionsModel.Step) -> String {
        let deleting = lists.willDelete(list) ? " Then all its messages go to Trash." : ""
        return switch step {
        case .working: ""
        case let .asking(true, destination): "Unsubscribe by sending a message to \(destination)?" + deleting
        case let .asking(false, destination): "The sender couldn’t be verified. Send the request to \(destination)?" + deleting
        case let .onPage(host): "Finish on the page at \(host)." + deleting
        case let .failed(reason, _): "Couldn’t unsubscribe. \(reason)" + (deleting.isEmpty ? "" : " Nothing was deleted.")
        }
    }

    private func button(_ title: String, isMain: Bool = false, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(SubtleButtonStyle(tint: isMain ? Theme.Palette.accentText : Theme.Palette.textPrimary))
            .fixedSize()
    }
}
