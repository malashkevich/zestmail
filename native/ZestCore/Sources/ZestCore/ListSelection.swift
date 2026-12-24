/// Several rows of a list chosen at once. Knows only the identities of the rows and their order on the screen, so it
/// outlives any change of the list: a row that moves stays selected.
///
/// Empty means that nothing is chosen this way; the row that is merely open is not in here.
public struct ListSelection<ID: Hashable & Sendable>: Equatable, Sendable {
    public private(set) var ids: Set<ID> = []
    /// Where a range starts: the row last clicked or toggled.
    public private(set) var anchor: ID?
    /// Where the keyboard is: the moving end of a range, the row that is toggled next.
    public private(set) var focus: ID?
    /// What was chosen apart from the current range: it stays when the range shrinks.
    private var outside: Set<ID> = []

    public init() {}

    public var isEmpty: Bool { ids.isEmpty }
    public var count: Int { ids.count }
    public func contains(_ id: ID) -> Bool { ids.contains(id) }

    /// Nothing is chosen, and the next range or step starts from this row.
    public mutating func reset(to id: ID? = nil) {
        ids = []
        outside = []
        anchor = id
        focus = id
    }

    /// Nothing is chosen, but the keyboard stays where it was.
    public mutating func clear() {
        ids = []
        outside = []
        anchor = focus
    }

    /// ⌘-click, X.
    public mutating func toggle(_ id: ID) {
        if ids.remove(id) == nil { ids.insert(id) }
        outside = ids
        anchor = id
        focus = id
    }

    /// ⇧-click: everything from the anchor to this row. A previous range from the same anchor is replaced.
    public mutating func extend(to id: ID, in order: [ID]) {
        guard let end = order.firstIndex(of: id) else { return }
        // The anchor may have left the list, or been folded away with its section.
        let start = anchor.flatMap { order.firstIndex(of: $0) } ?? focus.flatMap { order.firstIndex(of: $0) } ?? end
        anchor = order[start]
        ids = outside.union(order[min(start, end)...max(start, end)])
        focus = id
    }

    /// ⇧↑ and ⇧↓. Without a starting point, from the edge of the list.
    public mutating func extend(by offset: Int, in order: [ID]) {
        guard !order.isEmpty else { return }
        guard let index = focus.flatMap({ order.firstIndex(of: $0) }) else {
            return extend(to: offset >= 0 ? order[0] : order[order.count - 1], in: order)
        }
        extend(to: order[min(max(index + offset, 0), order.count - 1)], in: order)
    }

    /// J and K: the keyboard moves, the choice stays.
    public mutating func moveFocus(by offset: Int, in order: [ID]) {
        guard !order.isEmpty else { return }
        guard let index = focus.flatMap({ order.firstIndex(of: $0) }) else {
            focus = offset >= 0 ? order.first : order.last
            return
        }
        focus = order[min(max(index + offset, 0), order.count - 1)]
    }

    /// All of these, instead of what was chosen.
    public mutating func select(_ all: some Sequence<ID>) {
        ids = Set(all)
        outside = ids
        anchor = anchor.flatMap { ids.contains($0) ? $0 : nil }
        focus = focus.flatMap { ids.contains($0) ? $0 : nil }
    }

    /// The list has changed. What was in it and no longer is leaves the selection; what the list never had (it may be
    /// chosen without being loaded) stays.
    /// - Parameter renamed: the row that now stands for one that is gone, if there is one.
    public mutating func listChanged(from old: Set<ID>, to new: Set<ID>, renamed: (ID) -> ID? = { _ in nil }) {
        func current(_ id: ID) -> ID? { old.contains(id) && !new.contains(id) ? renamed(id) : id }
        ids = Set(ids.compactMap(current))
        outside = Set(outside.compactMap(current))
        anchor = anchor.flatMap(current)
        focus = focus.flatMap(current)
    }
}
