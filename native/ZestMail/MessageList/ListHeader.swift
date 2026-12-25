import SwiftUI
import ZestCore
import ZestStore

/// The column header: one bar with search, the list controls and new message. The mailbox name is the search
/// placeholder; a person filter, when there is one, sits under the bar.
struct ListHeader: View {
    let session: MailSession
    let focus: FocusState<ListFocus?>.Binding

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.xs) {
                SearchField(session: session, focus: focus)
                    .padding(.trailing, Theme.Space.xs)
                if session.search.isActive {
                    if session.canSaveSearchAsSplit {
                        ToolButton(systemImage: "rectangle.stack.badge.plus", help: "Save as Split…") { session.saveSearchAsSplit() }
                    }
                    ScopeMenu(session: session)
                } else if session.messageList.isInbox {
                    InboxModeMenu(session: session)
                }
                ListMenu(session: session)
                if session.status.isSyncing {
                    ProgressView().controlSize(.mini)
                        .frame(width: ToolMetrics.size, height: ToolMetrics.size)
                } else {
                    ToolButton(systemImage: "arrow.clockwise", help: ActionHint.text("Refresh", key: "⌘R")) {
                        session.refresh()
                    }
                }
                ComposeButton(help: ActionHint.text("New Message", key: "C")) { session.compose() }
                    .padding(.leading, Theme.Space.xs)
            }
            .padding(.horizontal, Theme.Space.m)
            .frame(height: Theme.Layout.headerHeight)
            .background(WindowDragArea())

            if let person = session.search.person {
                HStack {
                    PersonFilter(search: session.search, person: person)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.Space.m)
                .padding(.bottom, Theme.Space.s)
            }
            if !session.search.filters.isEmpty {
                SearchFilterRow(filters: session.search.filters) { session.search.remove($0) }
                    .padding(.bottom, Theme.Space.s)
            }
        }
    }
}

// MARK: - Bar buttons

private enum ToolMetrics {
    /// The square icon buttons of the bar (`.tool` in the design).
    static let size: CGFloat = 30
    static let radius: CGFloat = 7
}

/// The face of a bar button: an icon on a rounded square that shows hover, press and the active state.
private struct ToolLabel: View {
    let systemImage: String
    var isActive = false
    var isHovered = false
    var isPressed = false

    var body: some View {
        Image(systemName: systemImage)
            .font(Theme.Font.icon)
            .foregroundStyle(foreground)
            .frame(width: ToolMetrics.size, height: ToolMetrics.size)
            .background(RoundedRectangle(cornerRadius: ToolMetrics.radius).fill(background))
            .contentShape(Rectangle())
    }

    private var foreground: Color {
        if isActive { return Theme.Palette.accentText }
        return isHovered ? Theme.Palette.textPrimary : Theme.Palette.textSecondary
    }

    private var background: Color {
        if isActive { return Theme.Palette.accentSoft }
        if isPressed { return Theme.Palette.pressed }
        return isHovered ? Theme.Palette.hover : .clear
    }
}

private struct ToolButtonStyle: ButtonStyle {
    let systemImage: String
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        ToolLabel(systemImage: systemImage, isHovered: isHovered, isPressed: configuration.isPressed)
    }
}

/// A flat icon button of the bar.
private struct ToolButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(help, action: action)
            .buttonStyle(ToolButtonStyle(systemImage: systemImage, isHovered: isHovered))
            .onHover { isHovered = $0 }
            .help(help)
            .accessibilityLabel(help)
    }
}

/// New message: the lime fill is the brand colour, the icon on it is dark in both themes.
private struct ComposeButton: View {
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(Theme.Font.icon)
                .foregroundStyle(Theme.Palette.onZest)
                .frame(width: ToolMetrics.size, height: ToolMetrics.size)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                    .fill(isHovered ? Theme.Palette.zestHover : Theme.Palette.zest))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The search field. ↓ goes through the people and on to the results, Return opens the results, Esc first
/// removes the suggestions, then the search. ⌫ in an empty field removes the person filter (see
/// `MailSession.handleKey`).
private struct SearchField: View {
    let session: MailSession
    let focus: FocusState<ListFocus?>.Binding

    private var isFocused: Bool { focus.wrappedValue == .search }

    var body: some View {
        @Bindable var search = session.search
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.Palette.textTertiary)
            TextField("Search", text: $search.query,
                      prompt: Text(prompt).foregroundStyle(Theme.Palette.textTertiary))
                .textFieldStyle(.plain)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .focused(focus, equals: .search)
                .onSubmit(submit)
                .onKeyPress(.downArrow) {
                    if !search.moveSuggestion(1) { goToResults() }
                    return .handled
                }
                .onKeyPress(.upArrow) { search.moveSuggestion(-1) ? .handled : .ignored }
                .onKeyPress(.tab) { search.complete() ? .handled : .ignored }
                .onKeyPress(.escape) {
                    if search.isShowingSuggestions {
                        search.dismissSuggestions()
                        return .handled
                    }
                    search.clear()
                    focus.wrappedValue = .list
                    return .handled
                }
            if search.isActive || !search.query.isEmpty {
                Button {
                    search.clear()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(ActionHint.text("Clear Search", key: "Esc"))
                .accessibilityLabel("Clear Search")
            } else if !isFocused {
                Text("/")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(width: 18, height: 18)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 7)
        .fieldChrome(isFocused: isFocused)
        .contentShape(Rectangle())
        // A click on the magnifier or the padding around the text places the cursor too.
        .onTapGesture { focus.wrappedValue = .search }
        .onChange(of: isFocused, initial: true) { search.isFieldFocused = isFocused }
    }

    /// The mailbox name lives here: the column has no title row.
    private var prompt: String {
        let title = session.selectedMailboxTitle
        return title.isEmpty ? "Search" : "Search \(title)"
    }

    /// Return chooses a line only if it was reached with an arrow key: what is typed is text first of all.
    private func submit() {
        if session.search.chooseHighlighted() {
            focus.wrappedValue = .search
        } else {
            goToResults()
        }
    }

    /// Hand the keys over to the list. If the open message is not among the rows on the screen, the first one
    /// opens.
    private func goToResults() {
        session.search.remember()
        session.search.dismissSuggestions()
        focus.wrappedValue = .list
        let order = session.displayOrder
        if let current = session.selectedMessageID, order.contains(current) { return }
        if let first = order.first { session.selectedMessageID = first }
    }
}

/// A menu behind an icon button of the bar. The current choice is in the tooltip and the accessibility label.
private struct HeaderMenu<Content: View>: View {
    let systemImage: String
    let title: String
    let help: String
    /// The choice differs from the plain one: the button is tinted.
    let isActive: Bool
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false

    var body: some View {
        Menu(content: content) {
            ToolLabel(systemImage: systemImage, isActive: isActive, isHovered: isHovered)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help("\(help): \(title)")
        .accessibilityLabel("\(help): \(title)")
    }
}

/// What can be done with the whole list.
private struct ListMenu: View {
    let session: MailSession

    var body: some View {
        HeaderMenu(systemImage: "checklist", title: session.search.isActive ? "Search Results" : session.selectedMailboxTitle, help: "Whole List",
                   isActive: session.hasSelection) {
            Button("Mark All as Read") { session.markAllRead() }.disabled(!session.canMarkAllRead)
            Button("Select All") { session.selectAllRows() }.disabled(!session.canSelectRows)
            if session.hasSelection { Button("Clear Selection") { session.clearSelection() } }
        }
    }
}

/// How Inbox is arranged.
private struct InboxModeMenu: View {
    let session: MailSession

    var body: some View {
        let mode = session.messageList.inbox.mode
        HeaderMenu(systemImage: "sparkles", title: mode == .smart ? "Smart" : "New & Seen", help: "Inbox Sections",
                   isActive: mode == .smart) {
            Picker("Inbox Sections", selection: Binding(get: { mode }, set: { session.setInboxMode($0) })) {
                Text("Smart — Important, New & Seen").tag(InboxState.Mode.smart)
                Text("New & Seen").tag(InboxState.Mode.newest)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button("New Split…") { session.newSplit() }
        }
    }
}

/// Where to search. Trash and Junk are only here: "All Mail" does not include them.
private struct ScopeMenu: View {
    let session: MailSession

    var body: some View {
        let search = session.search
        let scopes = scopes
        HeaderMenu(systemImage: "line.3.horizontal.decrease", title: search.scope.title, help: "Search In",
                   isActive: search.scope != SearchModel.Scope()) {
            ForEach(scopes, id: \.mailbox) { scope in
                Toggle(scope.title, isOn: Binding(get: { search.scope == scope }, set: { _ in search.setScope(scope) }))
            }
        }
    }

    private var scopes: [SearchModel.Scope] {
        var result = [SearchModel.Scope()]
        let hidden = session.sidebar.roleNodes.filter { $0.role == .junk || $0.role == .trash }
        let current = session.selectedMailboxID.flatMap(session.sidebar.node(for:))
        for node in [current].compactMap({ $0 }).filter({ node in node.role != .all && !hidden.contains { $0.id == node.id } }) + hidden {
            result.append(.init(mailbox: node.id, role: node.role, title: node.title))
        }
        return result
    }
}

/// The person filter: a menu changes the role, the cross removes it.
private struct PersonFilter: View {
    let search: SearchModel
    let person: SearchModel.Person

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(ParticipantRole.allCases, id: \.self) { role in
                    Toggle(Self.menuTitle(role), isOn: Binding(get: { person.role == role }, set: { _ in search.setRole(role) }))
                }
            } label: {
                HStack(spacing: 4) {
                    Text(Self.prefix(person.role)).foregroundStyle(Theme.Palette.textSecondary)
                    Text(person.address.displayName).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            Button { search.removePerson() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ActionHint.text("Remove Filter", key: "⌫"))
            .accessibilityLabel("Remove Filter")
        }
        .font(Theme.Font.smallMedium)
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.accentSoft))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.accentEdge, lineWidth: 1))
        .help(person.address.email)
    }

    private static func prefix(_ role: ParticipantRole) -> String {
        switch role {
        case .with: "With"
        case .from: "From"
        case .to: "To"
        case .cc: "Cc"
        }
    }

    private static func menuTitle(_ role: ParticipantRole) -> String {
        switch role {
        case .with: "With — Anywhere"
        case .from: "From"
        case .to: "To"
        case .cc: "Cc"
        }
    }
}
