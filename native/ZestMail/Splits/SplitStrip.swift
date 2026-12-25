import SwiftUI
import ZestStore

/// The tabs over the list of Inbox. There is no strip until the user makes a split. What does not fit scrolls, and a menu
/// has all of them.
struct SplitStrip: View {
    let session: MailSession

    @State private var overflows = false

    var body: some View {
        let splits = session.splits
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: Theme.Space.xxs) {
                        ForEach(splits.order, id: \.self) { id in SplitTab(session: session, id: id).id(id) }
                    }
                    .padding(.horizontal, Self.fade)
                }
                // A scroller that is always visible would push the tabs up.
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .onScrollGeometryChange(for: Bool.self) { $0.contentSize.width > $0.containerSize.width + 1 } action: { overflows = $1 }
                .onChange(of: splits.selected, initial: true) { _, id in
                    proxy.scrollTo(id, anchor: .center)
                }
                .mask {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
                    }
                }
            }
            if overflows { allTabs }
            PlainIconButton(systemImage: "plus", help: "New Split…", tint: Theme.Palette.textTertiary) { session.newSplit() }
        }
        .padding(.leading, MessageRowView.inset + Theme.Space.xs - Self.fade / 2)
        .padding(.trailing, Theme.Space.m)
        .frame(height: 34)
        .padding(.bottom, Theme.Space.xxs)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inbox Splits")
    }

    /// The width over which a tab fades out at the edge.
    private static let fade: CGFloat = 8

    private var allTabs: some View {
        Menu {
            ForEach(session.splits.order, id: \.self) { id in
                let count = session.splits.unreadCount(of: id)
                Toggle(session.splits.title(of: id) + (count > 0 ? "  (\(count))" : ""),
                       isOn: Binding { session.splits.selected == id } set: { _ in session.selectSplit(id) })
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("All Splits")
        .accessibilityLabel("All Splits")
    }
}

private struct SplitTab: View {
    let session: MailSession
    /// nil: the main one.
    let id: SplitID?

    @State private var isHovered = false
    @State private var isTarget = false

    var body: some View {
        let splits = session.splits
        if let id, let split = splits.split(id) {
            face
                .draggable(Self.dragPrefix + String(id.rawValue)) { label.padding(Theme.Space.xs) }
                .dropDestination(for: String.self) { items, _ in
                    guard let text = items.first, text.hasPrefix(Self.dragPrefix), let raw = Int64(text.dropFirst(Self.dragPrefix.count)) else { return false }
                    splits.move(SplitID(rawValue: raw), to: id)
                    return true
                } isTargeted: { isTarget = $0 }
                .contextMenu { SplitMenuItems(session: session, split: split) }
        } else {
            face.contextMenu { Button("New Split…") { session.newSplit() } }
        }
    }

    private static let dragPrefix = "zestmail-split:"

    private var face: some View {
        let splits = session.splits, isSelected = splits.selected == id
        // Not a button: that would not let the tab be dragged.
        return label
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                .fill(isSelected ? Theme.Palette.accentSoft : isHovered || isTarget ? Theme.Palette.hover : .clear))
            .overlay {
                if isSelected { RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.accentEdge, lineWidth: 1) }
            }
            .contentShape(Rectangle())
            .onTapGesture { session.selectSplit(id) }
            .onHover { isHovered = $0 }
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(splits.title(of: id))
            .accessibilityValue("\(splits.unreadCount(of: id)) unread")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { session.selectSplit(id) }
    }

    private var label: some View {
        let splits = session.splits, isSelected = splits.selected == id, count = splits.unreadCount(of: id)
        return HStack(spacing: 5) {
            if id.map({ splits.problems[$0] != nil }) == true {
                Image(systemName: "exclamationmark.triangle").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.flag)
            } else {
                SplitIcon(split: splits.split(id))
            }
            Text(splits.title(of: id))
                .font(Theme.Font.smallMedium)
                .foregroundStyle(isSelected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 160)
                .fixedSize()
            if count > 0 {
                Text("\(count)")
                    .font(Theme.Font.count)
                    .foregroundStyle(isSelected ? Theme.Palette.accentText : Theme.Palette.textTertiary)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
    }

    private var help: String {
        let splits = session.splits
        guard let split = splits.split(id) else { return ActionHint.text("What no split has taken", key: "Tab") }
        return splits.problems[split.id] ?? split.query
    }
}

/// The mark of a split: its icon in its colour, a dot if it has only the colour, nothing if it has neither.
struct SplitIcon: View {
    let split: InboxSplit?

    var body: some View {
        if let symbol = split?.symbol {
            Image(systemName: symbol).font(Theme.Font.smallIcon).foregroundStyle(Self.color(split?.color) ?? Theme.Palette.textTertiary)
        } else if let color = Self.color(split?.color) {
            Circle().fill(color).frame(width: 7, height: 7)
        }
    }

    static func color(_ index: Int?) -> Color? {
        index.flatMap { Theme.Palette.labelTints.indices.contains($0) ? Theme.Palette.labelTints[$0] : nil }
    }
}

private struct SplitMenuItems: View {
    let session: MailSession
    let split: InboxSplit

    var body: some View {
        let splits = session.splits
        Button("Edit Split…") { splits.editing = split }
        Toggle("Notify About New Mail", isOn: Binding { split.notifies } set: { isOn in
            var new = split
            new.notifies = isOn
            Task { await splits.save(new) }
        })
        Divider()
        Button("Move Left") { splits.move(split.id, by: -1) }.disabled(!splits.canMove(split.id, by: -1))
        Button("Move Right") { splits.move(split.id, by: 1) }.disabled(!splits.canMove(split.id, by: 1))
        Divider()
        Button("New Split…") { session.newSplit() }
        Button("Delete Split…", role: .destructive) { splits.deletion = split }
    }
}

/// The editor and the question about deleting, in the main window.
struct SplitDialogs: ViewModifier {
    @Bindable var splits: SplitsModel
    let session: MailSession

    init(session: MailSession) { self.session = session; splits = session.splits }

    func body(content: Content) -> some View {
        content
            .sheet(item: $splits.editing) { split in SplitEditor(session: session, split: split, opensNew: true) { splits.editing = nil } }
            .modifier(SplitDeletionAlert(splits: splits, split: $splits.deletion))
    }
}

struct SplitDeletionAlert: ViewModifier {
    let splits: SplitsModel
    @Binding var split: InboxSplit?

    func body(content: Content) -> some View {
        content.alert("Delete “\(split?.name ?? "")”?", isPresented: Binding { split != nil } set: { if !$0 { split = nil } }, presenting: split) { split in
            Button("Delete", role: .destructive) { splits.remove(split.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Only the split is deleted. Its messages stay in Inbox.")
        }
    }
}
