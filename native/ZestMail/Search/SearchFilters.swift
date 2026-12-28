import SwiftUI
import ZestCore
import ZestSearch
import ZestStore

/// An operator of the search text as the header shows it.
struct SearchFilter: Identifiable, Equatable {
    var item: SearchOperator
    var title: String
    /// Why it changes nothing or finds nothing. nil: all is well.
    var problem: String?
    var id: Range<String.Index> { item.range }
}

extension SearchFilter {
    /// - Parameter container: the title of the container behind the name; nil if there is none.
    init(_ item: SearchOperator, container: String?) {
        self.item = item
        switch item.meaning {
        case .condition(let condition): title = Self.title(condition, value: item.value)
        case let .container(name, isNegated):
            title = (isNegated ? "Not in " : "In ") + (container ?? name)
            if container == nil { problem = "There is no folder or label called “\(name)”" }
        case .unfinished:
            title = "\(item.name):\(item.value)"
            problem = item.value.isEmpty ? "Nothing is written after “\(item.name):”" : "“\(item.name):” doesn’t know “\(item.value)”"
        }
    }

    private static func title(_ condition: SearchCondition, value: String) -> String {
        let not = condition.isNegated
        switch condition.test {
        case let .person(names, role):
            let prefix = switch role {
            case .with: "With"
            case .from: "From"
            case .to: "To"
            case .cc: "Cc"
            }
            return (not ? "Not \(prefix.lowercased()) " : "\(prefix) ") + names.joined(separator: " or ")
        case .subject(let text): return (not ? "Subject without “" : "Subject: “") + text + "”"
        case .text(let text): return (not ? "Without “" : "“") + text + "”"
        case .filename(let name): return (not ? "No file " : "File ") + name
        case .hasAttachment: return not ? "No attachments" : "Has attachment"
        case .local(.vip): return not ? "Not from VIPs" : "From VIPs"
        case .local(.mailingList): return not ? "No newsletters" : "Newsletters"
        case .local(.invitation): return not ? "No invitations" : "Has invitation"
        case .isUnread: return not ? "Read" : "Unread"
        case .isFlagged: return not ? "Not starred" : "Starred"
        case let .date(from, until):
            func day(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }
            let text = switch (from, until) {
            // The end is the first moment that no longer fits.
            case let (from?, until?):
                Calendar.current.dateInterval(of: .day, for: from)?.end == until ? day(from) : "\(day(from)) – \(day(until.addingTimeInterval(-1)))"
            case let (from?, nil): "Since \(day(from))"
            case let (nil, until?): "Before \(day(until))"
            case (nil, nil): value
            }
            return not ? "Not \(text)" : text
        }
    }
}

/// The recognized operators under the search field. They stay in its text; the cross takes one out of there.
struct SearchFilterRow: View {
    let filters: [SearchFilter]
    /// On both sides, inside what scrolls.
    var margin = Theme.Space.m
    let remove: (SearchFilter) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Theme.Space.xs) {
                ForEach(filters) { filter in
                    SearchFilterChip(filter: filter) { remove(filter) }
                }
            }
            .padding(.horizontal, margin)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: 24)
    }
}

/// Looks like the person filter. One that does not work is grey.
private struct SearchFilterChip: View {
    let filter: SearchFilter
    let remove: () -> Void

    var body: some View {
        let isProblem = filter.problem != nil
        HStack(spacing: 6) {
            if isProblem {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.Palette.textSecondary)
            }
            Text(filter.title)
                .foregroundStyle(isProblem ? Theme.Palette.textSecondary : Theme.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220)
                .fixedSize()
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(FlatButtonStyle(radius: 4, text: Theme.Palette.textSecondary, litText: Theme.Palette.textPrimary))
            .help("Remove Filter")
            .accessibilityLabel("Remove Filter: \(filter.title)")
        }
        .font(Theme.Font.smallMedium)
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(isProblem ? Theme.Palette.field : Theme.Palette.accentSoft))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
            .strokeBorder(isProblem ? Theme.Palette.hairlineStrong : Theme.Palette.accentEdge, lineWidth: 1))
        .help(filter.problem ?? filter.title)
    }
}

// MARK: - Rows above the results

/// A way to finish the operator being typed.
struct SearchCompletionRow: View {
    let completion: SearchCompletion
    let isHighlighted: Bool
    let choose: () -> Void

    var body: some View {
        SearchLineRow(systemImage: "line.3.horizontal.decrease", isHighlighted: isHighlighted, choose: choose) {
            Text(completion.insertion).font(Theme.Font.bodyMedium).foregroundStyle(Theme.Palette.textPrimary)
            Text(completion.detail).font(Theme.Font.small).foregroundStyle(Theme.Palette.textTertiary)
        } trailing: { _ in EmptyView() }
    }
}

/// What was searched for before: shown while the field has the cursor and nothing is written in it.
struct RecentSearches: View {
    let search: SearchModel
    let focus: FocusState<ListFocus?>.Binding

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack {
                    Text("Recent Searches").font(Theme.Font.sectionTitle).foregroundStyle(Theme.Palette.textPrimary)
                    Spacer(minLength: 0)
                    Button("Clear", action: search.clearRecents)
                        .buttonStyle(TextButtonStyle(text: Theme.Palette.accentText))
                        .font(Theme.Font.small)
                }
                .padding(.leading, MessageRowView.cardInset + MessageRowView.gutter)
                .padding(.trailing, MessageRowView.cardInset + Theme.Space.m)
                .frame(height: SectionBar.height)
                .overlay(alignment: .bottom) { Hairline() }
                .cardSlice(top: true)
                ForEach(Array(search.recents.enumerated()), id: \.element) { index, text in
                    SearchLineRow(systemImage: "clock", isHighlighted: search.highlightedSuggestion == index,
                                  choose: { search.choose(recent: text); focus.wrappedValue = .search }) {
                        Text(text).font(Theme.Font.body).foregroundStyle(Theme.Palette.textPrimary)
                    } trailing: { isHovered in
                        Button { search.removeRecent(text) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(FlatButtonStyle(radius: 4, text: Theme.Palette.textSecondary, litText: Theme.Palette.textPrimary))
                        .opacity(isHovered ? 1 : 0)
                        .help("Remove from Recent Searches")
                        .accessibilityLabel("Remove from Recent Searches")
                    }
                    .cardSlice(bottom: index == search.recents.count - 1)
                }
            }
            .padding(.bottom, Theme.Space.s)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Palette.listBackground)
    }
}

/// A line with an icon, as tall as it takes: both lists above consist of such.
private struct SearchLineRow<Content: View, Trailing: View>: View {
    let systemImage: String
    let isHighlighted: Bool
    let choose: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let trailing: (_ isHovered: Bool) -> Trailing

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: systemImage)
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: 14)
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s, content: content).lineLimit(1)
            Spacer(minLength: 0)
            trailing(isHovered)
        }
        .padding(.leading, MessageRowView.gutter)
        .padding(.trailing, Theme.Space.m)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: MessageRowView.cornerRadius)
            .fill(isHighlighted ? Theme.Palette.accentSoft : (isHovered ? Theme.Palette.hover : .clear)))
        .padding(.horizontal, MessageRowView.cardInset)
        .contentShape(Rectangle())
        .onTapGesture(perform: choose)
        .trackingHover($isHovered)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Choose", choose)
    }
}

// MARK: - Containers

extension SidebarModel {
    /// What `in:` can name.
    var searchContainers: [SearchContainer<MailboxID>] {
        func tree(_ nodes: [MailboxNode], under parent: String) -> [SearchContainer<MailboxID>] {
            nodes.flatMap { node in
                let path = parent.isEmpty ? node.title : "\(parent)/\(node.title)"
                return [SearchContainer(id: node.id, title: node.title, path: path)] + tree(node.children ?? [], under: path)
            }
        }
        return roleNodes.map { SearchContainer(id: $0.id, title: $0.title, path: $0.title, role: $0.role) } + tree(userNodes, under: "")
    }
}
