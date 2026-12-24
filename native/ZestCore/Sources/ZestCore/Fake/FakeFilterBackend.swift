import Foundation

/// Filters "on the server", in memory. They only exist: `FakeBackend` does not look at them. Like Gmail, it blocks addresses
/// and not domains.
public actor FakeFilterBackend: FilterBackend {
    public struct Filter: Hashable, Sendable {
        public var sender: SenderKey
        public var place: BlockedMailPlace
        public init(sender: SenderKey, place: BlockedMailPlace) { self.sender = sender; self.place = place }
    }
    private var made: [RemoteFilterID: Filter] = [:]
    private var next = 1
    private var failure: (any Error)?
    public private(set) var requests = 0

    public init() {}

    public nonisolated func canBlock(_ sender: SenderKey) -> Bool { !sender.isDomain }

    public func block(_ sender: SenderKey, to place: BlockedMailPlace) async throws -> RemoteFilterID {
        requests += 1
        if let failure { throw failure }
        let filter = Filter(sender: sender, place: place)
        if let known = made.first(where: { $0.value == filter }) { return known.key }
        let id = RemoteFilterID("filter-\(next)")
        next += 1
        made[id] = filter
        return id
    }

    public func removeFilter(_ id: RemoteFilterID) async throws {
        requests += 1
        if let failure { throw failure }
        made[id] = nil
    }

    public func filters() -> Set<Filter> { Set(made.values) }
    /// Every request fails until this is called with nil.
    public func setFailure(_ error: (any Error)?) { failure = error }
}
