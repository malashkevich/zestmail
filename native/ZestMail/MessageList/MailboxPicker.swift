import SwiftUI
import ZestCore
import ZestStore

/// Choosing where to move conversations, or which labels they have. Opened by a key, from the toolbar and from a row.
@Observable @MainActor
final class MailboxPicker: Identifiable {
    enum Kind { case move, labels }
    /// Where the popover points.
    enum Anchor: Equatable { case toolbar, row(MessageID) }
    enum Mark { case off, some, on }

    struct Item: Identifiable, Equatable {
        var node: MailboxNode
        /// With the names of the mailboxes it is in: "Clients / Acme".
        var path: String
        var id: MailboxID { node.id }
    }

    let kind: Kind
    let anchor: Anchor
    /// All messages the choice applies to, and how many conversations they are.
    let messages: [MessageID]
    let conversations: Int
    private let all: [Item]
    private let session: MailSession

    var query = "" {
        didSet { if query != oldValue { highlighted = 0 } }
    }
    private(set) var highlighted = 0
    /// Labels as the messages have them, and as they will after the changes made here.
    private var original: [MailboxID: Mark] = [:]
    private(set) var marks: [MailboxID: Mark] = [:]

    init(kind: Kind, anchor: Anchor, messages: [MessageID], conversations: Int, session: MailSession) {
        self.kind = kind
        self.anchor = anchor
        self.messages = messages
        self.conversations = conversations
        self.session = session
        all = session.pickerItems(kind)
    }

    /// Reads which labels the messages have.
    func load() async {
        guard kind == .labels else { return }
        var counts: [MailboxID: Int] = [:], total = 0
        for id in messages {
            guard let message = try? await session.store.message(id).fetch() else { continue }
            total += 1
            for mailbox in message.mailboxIDs { counts[mailbox, default: 0] += 1 }
        }
        guard original.isEmpty else { return }
        for item in all { original[item.id] = counts[item.id, default: 0] == 0 ? .off : counts[item.id] == total ? .on : .some }
        marks = original.merging(marks) { $1 }
    }

    /// Every word of the filter is somewhere in the path. Names that begin with it come first.
    var items: [Item] {
        let words = query.split(separator: " ")
        guard !words.isEmpty else { return all }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let found = all.filter { item in words.allSatisfy { item.path.range(of: $0, options: options) != nil } }
        let isFirst = { (item: Item) in item.node.title.range(of: words[0], options: options.union(.anchored)) != nil }
        return found.filter(isFirst) + found.filter { !isFirst($0) }
    }

    /// The name to offer to create: something is typed, and there is no such folder or label.
    var newName: String? {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session.capabilities.managesMailboxes, !name.isEmpty,
              !all.contains(where: { $0.path.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        return name
    }

    /// Creates it and does with it what the popover is for.
    func create(_ name: String) {
        let session = self.session, messages = self.messages, conversations = self.conversations
        // Labels ticked before are not lost.
        kind == .labels ? apply() : session.closePicker()
        session.createMailbox(named: name) { [kind] id in
            switch kind {
            case .move: session.move(messages, to: id, conversations: conversations)
            case .labels: session.changeLabels(messages, add: [id], remove: [], conversations: conversations)
            }
        }
    }

    func moveHighlight(_ offset: Int) {
        // The row that creates is the last one.
        let count = items.count + (newName == nil ? 0 : 1)
        if count > 0 { highlighted = min(max(highlighted + offset, 0), count - 1) }
    }

    func highlight(_ item: Item) {
        if let index = items.firstIndex(of: item) { highlighted = index }
    }

    func highlightNew() { highlighted = items.count }

    func toggle(_ item: Item) { marks[item.id] = marks[item.id] == .on ? .off : .on }

    /// Return: moves to the highlighted mailbox; with labels, changes the highlighted one and finishes.
    /// - Parameter stays: keep the popover open to change more labels.
    func submit(stays: Bool = false) {
        guard items.indices.contains(highlighted) else {
            if highlighted == items.count, let newName { create(newName) }
            return
        }
        choose(items[highlighted], stays: stays)
    }

    func choose(_ item: Item, stays: Bool) {
        switch kind {
        case .move:
            session.closePicker()
            session.move(messages, to: item.id, conversations: conversations)
        case .labels:
            toggle(item)
            if !stays { apply() }
        }
    }

    var hasChanges: Bool { marks != original }

    /// Closes the popover and changes the labels.
    func apply() {
        session.closePicker()
        let changed = marks.filter { original[$0.key] != $0.value }
        let add = changed.filter { $0.value == .on }.map(\.key), remove = changed.filter { $0.value == .off }.map(\.key)
        if !add.isEmpty || !remove.isEmpty { session.changeLabels(messages, add: add, remove: remove, conversations: conversations) }
    }
}

struct MailboxPickerView: View {
    @Bindable var picker: MailboxPicker
    let cancel: () -> Void
    @FocusState private var isFocused: Bool

    private static let rowHeight: CGFloat = 28
    private static let createID = "create"

    var body: some View {
        let items = picker.items
        VStack(spacing: 0) {
            TextField("Filter", text: $picker.query,
                      prompt: Text(picker.kind == .move ? "Move to…" : "Labels").foregroundStyle(Theme.Palette.textTertiary))
                .textFieldStyle(.plain)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, 9)
                .fieldChrome(isFocused: isFocused)
                .padding(Theme.Space.s)
                .onKeyPress(.downArrow) { picker.moveHighlight(1); return .handled }
                .onKeyPress(.upArrow) { picker.moveHighlight(-1); return .handled }
                .onKeyPress(.escape) { cancel(); return .handled }
                .onKeyPress(keys: [.return], phases: .down) { press in
                    picker.submit(stays: press.modifiers.contains(.shift))
                    return .handled
                }
            Hairline()
            if items.isEmpty, picker.newName == nil {
                Text(picker.query.isEmpty ? (picker.kind == .move ? "No other mailboxes" : "No labels yet") : "Nothing found")
                    .font(Theme.Font.small)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(height: 60)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                row(item, isHighlighted: index == picker.highlighted).id(item.id)
                            }
                            if let name = picker.newName { createRow(name, isHighlighted: picker.highlighted == items.count).id(Self.createID) }
                        }
                        .padding(5)
                    }
                    .frame(height: min(CGFloat(items.count + (picker.newName == nil ? 0 : 1)) * Self.rowHeight + 10, 290))
                    .onChange(of: picker.highlighted) { _, index in
                        if items.indices.contains(index) { proxy.scrollTo(items[index].id) } else { proxy.scrollTo(Self.createID) }
                    }
                }
            }
            if picker.kind == .labels {
                Hairline()
                HStack {
                    Text("⏎ apply   ⇧⏎ choose more")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Palette.textTertiary)
                    Spacer()
                    Button("Apply") { picker.apply() }
                        .buttonStyle(SubtleButtonStyle())
                        .disabled(!picker.hasChanges)
                        .opacity(picker.hasChanges ? 1 : 0.5)
                }
                .padding(Theme.Space.s)
            }
        }
        .frame(width: 260)
        // The fill is larger than the content so that the arrow is opaque too.
        .background(Theme.Palette.control.padding(-80))
        .onAppear { isFocused = true }
        .task { await picker.load() }
    }

    private func row(_ item: MailboxPicker.Item, isHighlighted: Bool) -> some View {
        Button { picker.choose(item, stays: true) } label: {
            HStack(spacing: Theme.Space.s) {
                if picker.kind == .labels { checkmark(picker.marks[item.id] ?? .off) }
                if item.node.role == nil, item.node.kind == .labels {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.tint(forName: item.node.title))
                        .frame(width: 8, height: 8)
                        .frame(width: 16)
                } else {
                    Image(systemName: item.node.systemImage)
                        .font(Theme.Font.smallIcon)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .frame(width: 16)
                }
                Text(item.path)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.s)
            .frame(height: Self.rowHeight)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(isHighlighted ? Theme.Palette.accentSoft : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { picker.highlight(item) } }
        .help(item.path)
        .accessibilityAddTraits(picker.marks[item.id] == .on ? .isSelected : [])
    }

    private func createRow(_ name: String, isHighlighted: Bool) -> some View {
        Button { picker.create(name) } label: {
            HStack(spacing: Theme.Space.s) {
                Image(systemName: "plus")
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 16)
                Text("Create “\(name)”")
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.s)
            .frame(height: Self.rowHeight)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(isHighlighted ? Theme.Palette.accentSoft : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { picker.highlightNew() } }
    }

    private func checkmark(_ mark: MailboxPicker.Mark) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(mark == .off ? Color.clear : Theme.Palette.accent)
            .overlay { if mark == .off { RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1) } }
            .overlay {
                if mark != .off {
                    Image(systemName: mark == .on ? "checkmark" : "minus")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Theme.Palette.onAccent)
                }
            }
            .frame(width: 15, height: 15)
            .accessibilityHidden(true)
    }
}

extension View {
    /// The popover of the picker opened from this place.
    func mailboxPicker(_ session: MailSession, at anchor: MailboxPicker.Anchor, kinds: [MailboxPicker.Kind] = [.move, .labels],
                       edge: Edge = .bottom) -> some View {
        let picker = session.picker.flatMap { $0.anchor == anchor && kinds.contains($0.kind) ? $0 : nil }
        return popover(isPresented: Binding { picker != nil } set: { isShown in
            // A click outside: the labels already ticked are not lost.
            if !isShown, let picker, session.picker === picker { picker.kind == .labels ? picker.apply() : session.closePicker() }
        }, arrowEdge: edge) {
            if let picker { MailboxPickerView(picker: picker) { session.closePicker() } }
        }
    }
}
