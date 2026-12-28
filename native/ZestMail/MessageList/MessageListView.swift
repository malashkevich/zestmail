import AppKit
import ZestCore
import ZestSearch
import ZestSmartInbox
import ZestStore
import SwiftUI

/// What accepts keys in the list column.
enum ListFocus: Hashable {
    case list, search
}

/// The message list: its own header (search, new message), the "New" and "Seen" sections, loading more at the
/// end. During an active search, people and found conversations replace the sections. Without `List`:
/// selection, hover, keys and scrolling to the selected row are our own.
struct MessageListView: View {
    let model: AppModel
    @Bindable var session: MailSession
    @FocusState private var focus: ListFocus?

    var body: some View {
        let list = session.messageList
        VStack(spacing: 0) {
            ListHeader(session: session, focus: $focus)
            if session.needsSignIn {
                ProblemBar(text: "Sign in again to get new mail.", button: "Sign In…") { model.signInAgain(to: session) }
            } else if let error = list.refreshError, !session.search.isActive, session.status.connection != .offline {
                // The status line in the sidebar already tells about the missing network.
                ProblemBar(text: error, button: "Try Again") { list.retry() }
            } else if session.preferences.value.mailNotifications, let blocked = model.notificationAccess.blocked {
                // The user wants to hear about new mail, and macOS will not show it.
                ProblemBar(text: "Notifications are off in macOS.", button: blocked == .notAsked ? "Allow…" : "Turn On…") {
                    if blocked == .notAsked { Task { await model.notificationAccess.ask() } } else { NotificationAccess.openSystemSettings() }
                }
            }
            if session.isShowingInboxMode { InboxModeBar(session: session) }
            if session.isShowingSplits { SplitStrip(session: session) }
            LocalDraftsStrip(session: session)
            LateSendsStrip(session: session)
            EmptyMailboxBar(session: session)
            SelectAllBar(session: session)
            ZStack {
                // During a search the container's list stays in place so as not to lose the scroll position.
                MailboxRows(session: session, focus: $focus)
                    .opacity(isCovered ? 0 : 1)
                    .allowsHitTesting(!isCovered)
                    .accessibilityHidden(isCovered)
                if let place = session.place, !session.search.isActive { SchedulePlaceView(session: session, place: place) }
                if session.search.isActive {
                    SearchRows(session: session, focus: $focus)
                } else if session.search.isShowingRecents {
                    RecentSearches(search: session.search, focus: $focus)
                }
            }
            .focusable(interactions: .edit)
            .focused($focus, equals: .list)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat], action: handle)
        }
        .background(Theme.Palette.listBackground)
        .onAppear {
            focus = .list
            // The mailbox may have synchronized while another one was on the screen.
            list.retryIfFailed()
        }
        .onChange(of: session.selectedMailboxID) { focus = .list }
        .onChange(of: session.place) { focus = .list }
        .onChange(of: session.focusRequest.number) { focus = session.focusRequest.field }
        .onChange(of: session.status.lastSyncedAt) { list.retryIfFailed() }
        .task {
            // While macOS is asking the user, its answer comes without a word to the app.
            while !Task.isCancelled {
                await model.notificationAccess.refresh()
                guard model.notificationAccess.permission == .notAsked else { break }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        // The user may be coming back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.notificationAccess.refresh() }
        }
    }

    /// Something else is in the place of the mailbox's messages.
    private var isCovered: Bool { session.search.isActive || session.place != nil }

    // MARK: - Keys

    /// Keys of the list. Nothing comes here while the cursor is in the search field.
    private func handle(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
        // Navigation repeats while a key is held, actions don't: otherwise a stuck "e" would go through the
        // whole mailbox.
        switch press.key {
        case .downArrow, .upArrow:
            let offset = press.key == .downArrow ? 1 : -1
            if press.modifiers.contains(.shift) { session.extendSelection(by: offset) } else { session.selectAdjacentMessage(offset) }
            return .handled
        case .escape:
            guard press.phase == .down else { return .handled }
            if session.search.isActive, !session.hasSelection { session.search.clear() } else { session.closeMessage() }
            return .handled
        default: break
        }
        let isShifted = press.modifiers.contains(.shift)
        // The second characters are the same keys in the Russian layout.
        switch press.characters.lowercased() {
        case "j", "о": session.moveCursor(1)
        case "k", "л": session.moveCursor(-1)
        case "x", "ч": if press.phase == .down { session.toggleSelectionAtCursor() }
        case "e", "у": if press.phase == .down { session.archiveSelected() }
        case "#", "№", "\u{8}", "\u{7F}", "\u{F728}":
            if press.phase == .down { session.trashSelected() }
        case "s", "ы": if press.phase == .down { session.toggleFlaggedSelected() }
        case "u", "г": if press.phase == .down { session.toggleReadSelected() }
        case "!": if press.phase == .down { session.toggleJunkSelected() }
        case "v", "м": if press.phase == .down { session.pickMailboxForSelected(.move) }
        // ⇧H is HubSpot's.
        case "h" where !isShifted, "р" where !isShifted: if press.phase == .down { session.pickLaterForSelected() }
        case "l", "д": if press.phase == .down { session.pickMailboxForSelected(.labels) }
        case "m" where !isShifted, "ь" where !isShifted: if press.phase == .down { return session.maybeOrMute() ? .handled : .ignored }
        case "/": focus = .search
        default: return .ignored
        }
        return .handled
    }
}

// MARK: - Container messages

/// Headers and messages are in one flat sequence rather than in nested sections: otherwise, when a message
/// moves from one section to another, `LazyVStack` shows it with the row from the previous section, with the
/// old note and highlighting.
///
/// The id of a row is the same in every section, so a row that changes section travels there instead of vanishing in one place
/// and appearing in another. In a mailbox it is the conversation: a new message in it moves the row it already has.
private enum ListItemID: Hashable {
    case header(AnyHashable)
    case section(InboxGroup)
    case conversation(ConversationKey)
    case row(MessageID)
}

private extension ListItem {
    var id: ListItemID {
        switch self {
        case let .header(kind, _, _): .section(kind)
        case let .row(row, _, _, _): .conversation(row.key)
        }
    }
}

private extension View {
    /// Goes to its new place in one piece, and what it passes does not show through.
    func travels() -> some View {
        background(Theme.Palette.listBackground).geometryGroup()
    }
}

/// Every part below reads only what it draws, so a change draws again only what it is about: the list knows where the rows are
/// (`MessageListModel.items`), a row what is in it (`ListRow`), and only the innermost view of a row what is selected.
private struct MailboxRows: View {
    let session: MailSession
    let focus: FocusState<ListFocus?>.Binding

    var body: some View {
        let list = session.messageList
        ScrollViewReader { proxy in
            ScrollView {
                RowStack(session: session, focus: focus).equatable()
            }
            .scrollContentBackground(.hidden)
            .background { SelectionFollower(session: session, proxy: proxy) }
            // Back from another mailbox: the open message is in sight again.
            .onAppear {
                if let key = list.selectedKey { proxy.scrollTo(ListItemID.conversation(key), anchor: .center) }
            }
        }
        // Another container is a new list, from the start.
        .id(list.place)
        .overlay { ListOverlay(session: session) }
    }
}

/// Keeps the selected row in sight. Draws nothing: it is apart from the list so that the list does not have to know what is
/// selected.
private struct SelectionFollower: View {
    let session: MailSession
    let proxy: ScrollViewProxy

    var body: some View {
        let list = session.messageList
        Color.clear
            .onChange(of: session.selectedMessageID) { _, id in
                // Minimal scrolling: the row simply becomes visible.
                if let key = id.flatMap(list.conversation(of:))?.id { proxy.scrollTo(ListItemID.conversation(key)) }
            }
            .onChange(of: session.cursorID) { _, id in
                if session.hasSelection, !session.search.isActive, let key = id.flatMap(list.conversation(of:))?.id {
                    proxy.scrollTo(ListItemID.conversation(key))
                }
            }
    }
}

private struct RowStack: View, Equatable {
    let session: MailSession
    let focus: FocusState<ListFocus?>.Binding
    /// The rows say "Yesterday": they are drawn again when the day changes.
    @State private var day = Calendar.current.startOfDay(for: Date())

    /// The binding is always the one of the same column.
    nonisolated static func == (a: RowStack, b: RowStack) -> Bool { a.session === b.session }

    var body: some View {
        rows(session.messageList)
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
                day = Calendar.current.startOfDay(for: Date())
            }
    }

    private func rows(_ list: MessageListModel) -> some View {
        PerfCount.note(.listBody)
        let showRecipients = list.showsRecipients
        return LazyVStack(spacing: 0) {
            ForEach(list.items, id: \.id) { item in
                switch item {
                case let .header(kind, count, isCollapsed):
                    InboxSectionHeader(kind: kind, count: count, isCollapsed: isCollapsed, session: session)
                        .sectionSlice(top: true, bottom: isCollapsed == true)
                        .travels()
                case let .row(row, previous, opensSection, closesSection):
                    MailboxRow(row: row, previous: previous, showRecipients: showRecipients, day: day, session: session, focus: focus)
                        .equatable()
                        .sectionSlice(top: opensSection, bottom: closesSection)
                        .travels()
                        .zIndex(list.travellers.contains(row.key) ? 1 : 0)
                }
            }
            MoreRows(list: list)
        }
        .padding(.bottom, Theme.Space.s)
    }
}

/// A row and what happens when it is clicked or comes into sight.
private struct MailboxRow: View, Equatable {
    let row: ListRow
    let previous: ConversationKey?
    let showRecipients: Bool
    let day: Date
    let session: MailSession
    let focus: FocusState<ListFocus?>.Binding

    nonisolated static func == (a: MailboxRow, b: MailboxRow) -> Bool {
        a.row === b.row && a.previous == b.previous && a.showRecipients == b.showRecipients && a.day == b.day && a.session === b.session
    }

    var body: some View {
        MailboxRowContent(row: row, previous: previous, showRecipients: showRecipients, day: day, session: session)
            .onTapGesture {
                focus.wrappedValue = .list
                if !session.selectWithClick(row.message.id) { session.openConversation(row.message.id) }
            }
            .onAppear {
                // The last row is on the screen: load the next page.
                let list = session.messageList
                if row.message.id == list.displayOrder.last, list.loadsMoreByItself { list.loadMore() }
            }
    }
}

private extension ListRow {
    /// Why the conversation is important, unless the flag on the row says it already.
    var shownReason: String? { reason == .flagged && message.isFlagged ? nil : reason?.label }
}

/// Finds out how the row looks now. Every change of the selection comes here for every row on the screen, so there is nothing
/// here but the question; `MessageRowView` is drawn again only if the answer is another one.
private struct MailboxRowContent: View {
    let row: ListRow
    let previous: ConversationKey?
    let showRecipients: Bool
    let day: Date
    let session: MailSession

    var body: some View {
        let list = session.messageList, message = row.message, selected = list.selectedKey
        let selection = session.selection, hasSelection = !selection.isEmpty
        MessageRowView(row: message, showRecipients: showRecipients,
                       isSelected: selected == row.key || selection.contains(row.key), session: session,
                       hasCursor: hasSelection && selection.focus == row.key,
                       // When the conversation returns or why it is back; otherwise why the message is important.
                       note: session.schedule.note(for: message, isInbox: list.isInbox) ?? row.shownReason, category: row.category,
                       showsDivider: previous.map { $0 != selected && !selection.contains($0) } ?? false, day: day)
            .equatable()
    }
}

/// The end of the list: older mail, while there is any.
private struct MoreRows: View {
    let list: MessageListModel

    var body: some View {
        if list.state == .loaded && (list.hasMore || list.loadMoreError != nil) { ListFooter(list: list) }
    }
}

private struct ListOverlay: View {
    let session: MailSession

    var body: some View { overlay(session.messageList) }

    @ViewBuilder
    private func overlay(_ list: MessageListModel) -> some View {
        switch list.state {
        case .idle:
            // While there are no containers at all, the sidebar tells about loading or an error.
            if session.sidebar.state == .loaded {
                StateMessage(systemImage: "tray", title: "No Mailbox Selected")
            }
        case .loading:
            ProgressView().controlSize(.small)
        case let .failed(message):
            StateMessage(systemImage: "exclamationmark.triangle", title: "Couldn’t Load Messages",
                         message: message, actionTitle: "Try Again") { list.retry() }
        case .loaded:
            // If the server has more messages, an empty list will load them itself (see ListFooter).
            if list.items.isEmpty, !list.hasMore {
                if session.isShowingSplits {
                    StateMessage(systemImage: "tray", title: "No Messages", message: "Nothing in Inbox belongs to “\(session.splits.title(of: session.splits.selected))”.")
                } else {
                    StateMessage(systemImage: "tray", title: "No Messages", message: "This mailbox is empty.")
                }
            }
        }
    }
}

// MARK: - Search results

private struct SearchRows: View {
    let session: MailSession
    let focus: FocusState<ListFocus?>.Binding

    private static let topID = "search-results"

    var body: some View {
        let search = session.search
        let terms = search.highlightTerms
        let highlighter = terms.isEmpty ? nil : SearchHighlighter(terms: terms)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if !search.completions.isEmpty {
                        SectionBar(title: "Filters").sectionSlice(top: true)
                        ForEach(Array(search.completions.enumerated()), id: \.element.id) { index, completion in
                            SearchCompletionRow(completion: completion, isHighlighted: search.highlightedSuggestion == index) {
                                search.choose(completion)
                                focus.wrappedValue = .search
                            }
                            .sectionSlice(bottom: index == search.completions.count - 1)
                        }
                    }
                    if !search.suggestions.isEmpty {
                        SectionBar(title: "People").sectionSlice(top: true)
                        ForEach(Array(search.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                            SuggestionRow(suggestion: suggestion, isHighlighted: search.highlightedSuggestion == index + search.completions.count,
                                          choose: { search.choose(suggestion); focus.wrappedValue = .search },
                                          write: { session.compose(to: suggestion.person) })
                                .sectionSlice(bottom: index == search.suggestions.count - 1)
                        }
                    }
                    ForEach(items(search)) { item in
                        switch item {
                        case let .header(section): header(section).sectionSlice(top: true)
                        case let .hit(hit, previous, edges):
                            row(hit.row, previous: previous, note: note(hit), highlighter: highlighter,
                                matches: hit.others.isEmpty ? nil : .init(
                                    count: hit.others.count, isExpanded: search.expanded.contains(hit.id),
                                    toggle: { search.toggleExpanded(hit.id) }))
                                .sectionSlice(top: edges.top, bottom: edges.bottom)
                        case let .other(message, previous, edges):
                            row(message, previous: previous, highlighter: highlighter).padding(.leading, Theme.Space.l)
                                .sectionSlice(top: edges.top, bottom: edges.bottom)
                        }
                    }
                    if !search.results.isEmpty { ServerFooter(search: search) }
                }
                .padding(.bottom, Theme.Space.s)
                .id(Self.topID)
            }
            .scrollContentBackground(.hidden)
            .onChange(of: session.selectedMessageID) { _, id in
                if let id, search.row(for: id) != nil { proxy.scrollTo(ListItemID.row(id)) }
            }
            .onChange(of: session.cursorID) { _, id in
                if let id, session.hasSelection { proxy.scrollTo(ListItemID.row(id)) }
            }
            .onChange(of: search.query) { proxy.scrollTo(Self.topID, anchor: .top) }
            .onChange(of: search.person) { proxy.scrollTo(Self.topID, anchor: .top) }
        }
        .overlay { if search.results.isEmpty, search.completions.isEmpty { empty(search) } }
    }

    private enum Item: Identifiable {
        case header(SearchResultRow.Section)
        /// `previous` is the row right above in the same section; nil for the first one. `edges` says whether the band of the
        /// section starts or ends with the row.
        case hit(SearchHit, previous: MessageID?, edges: Edges)
        /// One more found message of the same conversation.
        case other(MessageRow, previous: MessageID?, edges: Edges)
        var id: ListItemID {
            switch self {
            case let .header(section): .header(section)
            case let .hit(hit, _, _): .row(hit.id)
            case let .other(row, _, _): .row(row.id)
            }
        }

        struct Edges {
            var top = false
            var bottom = false
        }

        /// The same row at the end of its section.
        var closing: Item {
            switch self {
            case .header: self
            case let .hit(hit, previous, edges): .hit(hit, previous: previous, edges: .init(top: edges.top, bottom: true))
            case let .other(row, previous, edges): .other(row, previous: previous, edges: .init(top: edges.top, bottom: true))
            }
        }
    }

    private func items(_ search: SearchModel) -> [Item] {
        let sections = SearchResultRow.Section.allCases.map { section in (section, search.results.filter { $0.section == section }) }
            .filter { !$0.1.isEmpty }
        // A single section needs no header if there are no people above it.
        let hasHeaders = sections.count > 1 || search.isShowingSuggestions || sections.first?.0 == .copyOnly
        var items: [Item] = []
        for (section, hits) in sections {
            if hasHeaders { items.append(.header(section)) }
            var previous: MessageID?
            for hit in hits {
                // Without a header the first row opens the section.
                items.append(.hit(hit, previous: previous, edges: .init(top: !hasHeaders && previous == nil)))
                previous = hit.id
                guard search.expanded.contains(hit.id) else { continue }
                for other in hit.others {
                    items.append(.other(other, previous: previous, edges: .init()))
                    previous = other.id
                }
            }
            if let last = items.popLast() { items.append(last.closing) }
        }
        return items
    }

    private func row(_ row: MessageRow, previous: MessageID?, note: String? = nil, highlighter: SearchHighlighter?,
                     matches: MessageRowView.Matches? = nil) -> some View {
        MessageRowView(row: row, showRecipients: row.from.first.map(session.isOwn) ?? false,
                       isSelected: session.selectedMessageID == row.id || session.isPicked(row.id), session: session,
                       hasCursor: session.hasCursor(row.id), highlighter: highlighter, note: note, matches: matches,
                       showsDivider: previous.map { $0 != session.selectedMessageID && !session.isPicked($0) } ?? false,
                       day: Calendar.current.startOfDay(for: Date()))
            .onTapGesture {
                focus.wrappedValue = .list
                if session.selectWithClick(row.id) { return }
                session.search.remember()
                session.selectedMessageID = row.id
            }
    }

    private func note(_ hit: SearchHit) -> String? { hit.isInText ? "In message text" : nil }

    private func header(_ section: SearchResultRow.Section) -> some View {
        switch section {
        case .top: SectionBar(title: "Top Results")
        case .other: SectionBar(title: "Messages")
        case .copyOnly: SectionBar(title: "Only in Copy")
        }
    }

    /// Until the server has answered, "nothing found" is not true yet.
    @ViewBuilder
    private func empty(_ search: SearchModel) -> some View {
        if search.isSearching || search.serverState == .searching {
            VStack(spacing: Theme.Space.s) {
                ProgressView().controlSize(.small)
                if !search.isSearching {
                    Text("Searching the mail server…").font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary)
                }
            }
        } else if search.isIncomplete {
            StateMessage(systemImage: "magnifyingglass", title: "Keep Typing", message: "The filter needs a value.")
        } else {
            switch search.serverState {
            case let .failed(message):
                StateMessage(systemImage: "magnifyingglass", title: "Nothing Found on This Mac", message: message,
                             actionTitle: "Search Server Again") { search.searchOlderMail() }
            case .more:
                StateMessage(systemImage: "magnifyingglass", title: "No Results Yet", message: "Older mail hasn’t been searched.",
                             actionTitle: "Search Older Mail") { search.searchOlderMail() }
            case .idle, .searching, .complete:
                StateMessage(systemImage: "magnifyingglass", title: "No Results",
                             message: search.filters.lazy.compactMap(\.problem).first.map { $0 + "." } ?? "No messages match your search.")
            }
        }
    }
}

/// A person above the results: choose as a filter or write to them right away.
private struct SuggestionRow: View {
    let suggestion: PersonSuggestion
    let isHighlighted: Bool
    let choose: () -> Void
    let write: () -> Void

    @State private var isHovered = false

    var body: some View {
        let person = suggestion.person
        HStack(spacing: Theme.Space.s) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(person.displayName).font(Theme.Font.bodyMedium).foregroundStyle(Theme.Palette.textPrimary)
                    if !suggestion.rest.isEmpty {
                        Text("+ “\(suggestion.rest)”").font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                if person.displayName != person.email {
                    Text(person.email).font(Theme.Font.small).foregroundStyle(Theme.Palette.textTertiary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            Button("Write", action: write)
                .buttonStyle(SubtleButtonStyle())
                .help("New Message to \(person.email)")
        }
        .padding(.leading, MessageRowView.gutter)
        .padding(.trailing, Theme.Space.m)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: MessageRowView.cornerRadius)
            .fill(isHighlighted ? Theme.Palette.accentSoft : (isHovered ? Theme.Palette.hover : .clear)))
        .padding(.horizontal, MessageRowView.inset)
        .contentShape(Rectangle())
        .onTapGesture(perform: choose)
        .onHover { isHovered = $0 }
        .help("Show mail with \(person.email)")
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Show Mail", choose)
    }
}

/// How the server search is going: running, failed, whether there are older messages.
private struct ServerFooter: View {
    let search: SearchModel

    var body: some View {
        VStack(spacing: Theme.Space.xs) {
            switch search.serverState {
            case .idle: EmptyView()
            case .searching:
                HStack(spacing: Theme.Space.s) {
                    ProgressView().controlSize(.mini)
                    caption("Searching the mail server…")
                }
            case .more:
                Button("Search Older Mail") { search.searchOlderMail() }.buttonStyle(SubtleButtonStyle())
            case .complete: caption("All mail has been searched.")
            case let .failed(message):
                caption("Showing only mail on this Mac. \(message)")
                Button("Try Again") { search.searchOlderMail() }.buttonStyle(SubtleButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(Theme.Space.m)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(Theme.Font.small)
            .foregroundStyle(Theme.Palette.textSecondary)
            .multilineTextAlignment(.center)
    }
}

// MARK: - List parts

/// The title of a section, at the top of it: aligned with the text of the rows, a hairline under it.
struct SectionBar: View {
    let title: String
    var count: Int?

    static let height: CGFloat = 36

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(Theme.Font.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            if let count {
                Text("\(count)")
                    .font(Theme.Font.meta)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .contentTransition(.numericText(value: Double(count)))
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, MessageRowView.inset + MessageRowView.gutter)
        .padding(.trailing, MessageRowView.inset + Theme.Space.m)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) { Hairline() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Sections

extension View {
    /// A part of a section. A section is a band across the column, lighter than the list background, with a hairline above
    /// and below and a gap before it. The list is flat, so every header and row draws its own piece of the band.
    func sectionSlice(top: Bool = false, bottom: Bool = false) -> some View {
        modifier(SectionSlice(top: top, bottom: bottom))
    }
}

private struct SectionSlice: ViewModifier {
    let top: Bool
    let bottom: Bool

    func body(content: Content) -> some View {
        content
            .background(Theme.Palette.card)
            .overlay(alignment: .top) { if top { Hairline() } }
            .overlay(alignment: .bottom) { if bottom { Hairline() } }
            .padding(.top, top ? Theme.Space.s : 0)
    }
}

/// Above Trash and Junk: deletes everything in them. Not shown where the server does not allow it.
private struct EmptyMailboxBar: View {
    let session: MailSession

    var body: some View {
        if !session.search.isActive, let node = session.selectedMailboxID.flatMap(session.sidebar.node(for:)),
           session.canEmpty(node), !session.messageList.isEmpty {
            HStack(spacing: Theme.Space.s) {
                if session.emptying.contains(node.id) {
                    ProgressView().controlSize(.mini)
                    Text("Emptying \(node.title)…").font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary)
                } else {
                    Spacer(minLength: 0)
                    Button("Empty \(node.title)…") { session.askToEmpty(node) }
                        .buttonStyle(.plain)
                        .font(Theme.Font.smallMedium)
                        .foregroundStyle(Theme.Palette.accentText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, MessageRowView.inset + MessageRowView.gutter)
            .padding(.trailing, MessageRowView.inset + Theme.Space.m)
            .frame(height: 30)
        }
    }
}

/// The container could not be refreshed, but messages from the database are visible.
private struct ProblemBar: View {
    let text: String
    let button: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: "exclamationmark.triangle")
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.flag)
            Text(text)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(1)
                .help(text)
            Spacer(minLength: 0)
            Button(button, action: action)
                .buttonStyle(.plain)
                .font(Theme.Font.smallMedium)
                .foregroundStyle(Theme.Palette.accentText)
                .fixedSize()
        }
        .padding(.leading, MessageRowView.inset + MessageRowView.gutter)
        .padding(.trailing, MessageRowView.inset + Theme.Space.m)
        .frame(height: 30)
        .background(Theme.Palette.listBackground)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

private struct ListFooter: View {
    let list: MessageListModel

    var body: some View {
        HStack {
            Spacer()
            if list.isLoadingMore {
                ProgressView().controlSize(.small)
            } else if let error = list.loadMoreError {
                VStack(spacing: Theme.Space.xs) {
                    Text(error)
                        .font(Theme.Font.small)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .multilineTextAlignment(.center)
                    Button("Try Again") { list.loadMore() }
                        .buttonStyle(SubtleButtonStyle())
                }
            } else {
                Button(list.loadsMoreByItself ? "Load More" : "Load Earlier Mail") { list.loadMore() }
                    .buttonStyle(.plain)
                    .font(Theme.Font.smallMedium)
                    .foregroundStyle(Theme.Palette.accentText)
                    .onAppear { if list.loadsMoreByItself { list.loadMore() } }
            }
            Spacer()
        }
        .padding(.vertical, Theme.Space.m)
    }
}
