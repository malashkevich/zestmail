import Observation
import SwiftUI
import ZestCore
import ZestSearch
import ZestStore

/// What to start a split with: a query the user can change.
struct SplitSuggestion: Identifiable {
    var title: String
    var query: String
    var icon: String
    var color: Int
    var id: String { title }

    /// - Parameter domain: that of the mailbox, if it is a company's.
    static func all(domain: String?) -> [SplitSuggestion] {
        [SplitSuggestion(title: "VIPs", query: "is:vip", icon: "star", color: 2),
         SplitSuggestion(title: "Newsletters", query: "is:newsletter", icon: "newspaper", color: 0),
         SplitSuggestion(title: "Calendar", query: "has:invitation", icon: "calendar", color: 3),
         SplitSuggestion(title: "Attachments", query: "has:attachment", icon: "paperclip", color: 4)]
            + (domain.map { [SplitSuggestion(title: "Team", query: "from:\($0)", icon: "person.2", color: 1)] } ?? [])
            + [SplitSuggestion(title: "Notifications", query: "from:noreply,no-reply,donotreply,do-not-reply,notification,notifications,alerts,mailer-daemon", icon: "bell", color: 5)]
    }
}

/// A split being made or changed. Counts what the query finds while it is typed.
@Observable @MainActor
final class SplitEditorModel {
    var split: InboxSplit
    var query: String {
        didSet {
            guard query != oldValue else { return }
            areCompletionsDismissed = false
            queryChanged()
        }
    }
    private(set) var filters: [SearchFilter] = []
    private(set) var completions: [SearchCompletion] = []
    /// Reached with the arrow keys.
    private(set) var highlighted: Int?
    /// Nothing to look for yet.
    private(set) var isIncomplete = true
    /// Conversations in Inbox. nil: being counted.
    private(set) var count: Int?

    let isNew: Bool
    @ObservationIgnored private let session: MailSession
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var match: SearchMatch?
    @ObservationIgnored private var areCompletionsDismissed = true
    /// The name came from a suggestion, so the next one may replace it.
    @ObservationIgnored private var suggestedName: String?

    init(session: MailSession, split: InboxSplit) {
        self.session = session
        self.split = split
        query = split.query
        isNew = split.id.rawValue == 0
        queryChanged()
    }

    var canSave: Bool { !name.isEmpty && !isIncomplete }
    private var name: String { split.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// As it is to be saved.
    var result: InboxSplit {
        var result = split
        result.name = name
        result.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    func choose(_ suggestion: SplitSuggestion) {
        if name.isEmpty || split.name == suggestedName { split.name = suggestion.title; suggestedName = suggestion.title }
        split.icon = suggestion.icon
        split.color = suggestion.color
        query = suggestion.query
        dismissCompletions()
    }

    func remove(_ filter: SearchFilter) {
        guard filters.contains(filter) else { return }
        query = SearchQuery.removing(filter.item, from: query)
        dismissCompletions()
    }

    // MARK: - Completions

    func choose(_ completion: SearchCompletion) { query = completion.text }

    func complete() -> Bool {
        guard !completions.isEmpty else { return false }
        choose(completions[highlighted ?? 0])
        return true
    }

    func moveHighlight(_ offset: Int) -> Bool {
        guard !completions.isEmpty else { return false }
        let next = (highlighted ?? -1) + offset
        highlighted = next < 0 ? nil : min(next, completions.count - 1)
        return true
    }

    @discardableResult
    func dismissCompletions() -> Bool {
        guard !completions.isEmpty else { return false }
        areCompletionsDismissed = true
        completions = []
        highlighted = nil
        return true
    }

    // MARK: - What it finds

    private func queryChanged() {
        let known = session.sidebar.searchContainers
        let (request, filters) = SearchRequest.make(query, owner: session.email, containers: known, isBeingTyped: true)
        self.filters = filters
        isIncomplete = request.isIncomplete
        highlighted = nil
        completions = areCompletionsDismissed ? []
            : completeSearch(query, people: session.directory.people, containers: known.map { ($0.operatorValue, $0.title) }, limit: 5)
        let match = request.match(), isFirst = task == nil
        guard match != self.match || isFirst else { return }
        self.match = match
        task?.cancel()
        guard let match, let inbox = known.first(where: { $0.role == .inbox })?.id else {
            count = 0
            return
        }
        count = nil
        let found = session.store.conversationCount(of: match, in: inbox, of: session.accountID)
        task = Task { [weak self] in
            do {
                if !isFirst { try await Task.sleep(for: .milliseconds(150)) }
                for try await count in found.values {
                    guard let self, !Task.isCancelled else { return }
                    self.count = count
                }
            } catch {}
        }
    }

    func cancel() { task?.cancel() }
}

struct SplitEditor: View {
    let session: MailSession
    /// A new one is shown at once.
    let opensNew: Bool
    let close: () -> Void

    @State private var model: SplitEditorModel
    @FocusState private var focus: Field?

    private enum Field { case name, query }

    init(session: MailSession, split: InboxSplit, opensNew: Bool, close: @escaping () -> Void) {
        self.session = session; self.opensNew = opensNew; self.close = close
        _model = State(initialValue: SplitEditorModel(session: session, split: split))
    }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(model.isNew ? "New Split" : "Edit Split")
                    .font(Theme.Font.columnTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text("A tab over Inbox with the conversations a search finds. Each conversation is in the first split that finds it.")
                    .font(Theme.Font.small)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isNew { suggestions }
            labeled("Name") {
                TextField("Name", text: $model.split.name, prompt: Text("Newsletters").foregroundStyle(Theme.Palette.textTertiary))
                    .textFieldStyle(.plain)
                    .font(Theme.Font.body)
                    .focused($focus, equals: .name)
                    .padding(.horizontal, 9)
                    .fieldChrome(isFocused: focus == .name)
            }
            labeled("Search") { queryField }
                // The completions lie over what comes next.
                .zIndex(1)
            labeled("Mark") { mark }
            VStack(spacing: Theme.Space.s) {
                option("Also keep in \(SplitsModel.mainTitle)", isOn: $model.split.keepsInMain)
                option("Notify about new mail", isOn: $model.split.notifies)
            }
            HStack(spacing: Theme.Space.s) {
                Spacer()
                Button("Cancel", action: close)
                    .buttonStyle(SubtleButtonStyle(height: 30))
                    .keyboardShortcut(.cancelAction)
                Button(model.isNew ? "Create" : "Save", action: save)
                    .buttonStyle(ZestButtonStyle())
                    // Return takes a highlighted completion first.
                    .keyboardShortcut(model.highlighted == nil ? .defaultAction : nil)
                    .disabled(!model.canSave)
                    .opacity(model.canSave ? 1 : 0.5)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 460)
        .background(Theme.Palette.card)
        .onAppear { focus = model.isNew && !model.query.isEmpty || !model.isNew ? .name : .query }
        .onDisappear { model.cancel() }
    }

    private func save() {
        guard model.canSave else { return }
        let result = model.result
        Task {
            await session.saveSplit(result, opens: opensNew)
            close()
        }
    }

    private func labeled(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            Text(title)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: 48, height: 30, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func option(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).font(Theme.Font.body).foregroundStyle(Theme.Palette.textPrimary)
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 48 + Theme.Space.m)
    }

    // MARK: Parts

    private var suggestions: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Theme.Space.s), count: 3), spacing: Theme.Space.s) {
            ForEach(SplitSuggestion.all(domain: session.ownDomain)) { suggestion in
                let isChosen = model.query == suggestion.query
                Button { model.choose(suggestion) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: suggestion.icon).font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.labelTints[suggestion.color])
                            .frame(width: 14)
                        Text(suggestion.title).font(Theme.Font.smallMedium).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(isChosen ? Theme.Palette.accentSoft : Theme.Palette.control))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                        .strokeBorder(isChosen ? Theme.Palette.accentEdge : Theme.Palette.hairlineStrong, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(suggestion.query)
            }
        }
    }

    private var queryField: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            TextField("Search", text: $model.query, prompt: Text("from:example.com is:unread").foregroundStyle(Theme.Palette.textTertiary))
                .textFieldStyle(.plain)
                .font(Theme.Font.body)
                .focused($focus, equals: .query)
                .onSubmit { if model.highlighted != nil { _ = model.complete() } }
                .onKeyPress(.tab) { model.complete() ? .handled : .ignored }
                .onKeyPress(.downArrow) { model.moveHighlight(1) ? .handled : .ignored }
                .onKeyPress(.upArrow) { model.moveHighlight(-1) ? .handled : .ignored }
                .onKeyPress(.escape) { model.dismissCompletions() ? .handled : .ignored }
                .padding(.horizontal, 9)
                .fieldChrome(isFocused: focus == .query)
                .overlay(alignment: .topLeading) { if focus == .query, !model.completions.isEmpty { completions.offset(y: 34) } }
                .zIndex(1)
            if !model.filters.isEmpty { SearchFilterRow(filters: model.filters, margin: 0) { model.remove($0) } }
            Text(preview)
                .font(Theme.Font.small)
                .foregroundStyle(model.filters.contains { $0.problem != nil } ? Theme.Palette.flagText : Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var completions: some View {
        VStack(spacing: 0) {
            ForEach(Array(model.completions.enumerated()), id: \.element.id) { index, completion in
                SearchCompletionRow(completion: completion, isHighlighted: model.highlighted == index) { model.choose(completion); focus = .query }
            }
        }
        .padding(.vertical, Theme.Space.xs)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.canvas).shadow(color: .black.opacity(0.2), radius: 8, y: 3))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
    }

    private var preview: String {
        if model.isIncomplete { return "Type what you would type in the search field." }
        if let problem = model.filters.lazy.compactMap(\.problem).first { return problem + "." }
        guard let count = model.count else { return "Counting…" }
        return count == 0 ? "Matches nothing in Inbox yet." : "Matches \(count) \(count == 1 ? "conversation" : "conversations") in Inbox."
    }

    private var mark: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.xxs) {
                ForEach([nil] + InboxSplit.icons.map(Optional.some), id: \.self) { icon in
                    choice(isChosen: model.split.symbol == icon, name: icon ?? "No icon") { model.split.icon = icon } face: {
                        Image(systemName: icon ?? "nosign").font(Theme.Font.smallIcon)
                            .foregroundStyle(icon == nil ? Theme.Palette.textTertiary : SplitIcon.color(model.split.color) ?? Theme.Palette.textSecondary)
                    }
                }
            }
            HStack(spacing: Theme.Space.xxs) {
                ForEach([nil] + Theme.Palette.labelTints.indices.map(Optional.some), id: \.self) { color in
                    choice(isChosen: model.split.color == color, name: color.map { "Colour \($0 + 1)" } ?? "No colour") { model.split.color = color } face: {
                        if let tint = SplitIcon.color(color) {
                            Circle().fill(tint).frame(width: 12, height: 12)
                        } else {
                            Image(systemName: "nosign").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.textTertiary)
                        }
                    }
                }
            }
        }
    }

    private func choice(isChosen: Bool, name: String, choose: @escaping () -> Void, @ViewBuilder face: () -> some View) -> some View {
        Button(action: choose) {
            face()
                .frame(width: 22, height: 24)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(isChosen ? Theme.Palette.accentSoft : .clear))
                .overlay { if isChosen { RoundedRectangle(cornerRadius: Theme.Radius.small).strokeBorder(Theme.Palette.accentEdge, lineWidth: 1) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
