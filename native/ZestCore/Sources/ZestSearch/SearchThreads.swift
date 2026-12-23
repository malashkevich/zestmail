import Foundation
import ZestCore

/// A result row: a thread with the messages found in it.
public struct SearchThread: Sendable, Hashable {
    /// The message the thread opens at: the best match, or the newest one when sorting by date.
    public var message: SearchableMessage
    /// All found messages of the thread, newest first.
    public var matches: [SearchableMessage]
    /// One of the three best, shown above the rest.
    public var isTop: Bool
}

public enum SearchOrder: String, Sendable, Codable {
    /// Up to three best threads, then the rest by date.
    case relevance
    case newest
}

/// Removes copies, collects messages into threads and sorts.
///
/// - `messages`: candidates that have already passed the filters. A match in the body may not show in the
///   preview.
/// - `containers`: with labels, `id` itself denotes a message wherever it is; with folders, copies are
///   recognized by Message-ID.
public func searchThreads(_ messages: [SearchableMessage], terms: [String], participant: String? = nil,
                          order: SearchOrder = .relevance, containers: ContainerKind = .folders,
                          context: SearchRankingContext = SearchRankingContext()) -> [SearchThread] {
    var links = ThreadLinks()
    var unique: [(message: SearchableMessage, node: ThreadNode)] = []
    var positions: [ThreadNode: Int] = [:]
    for message in messages {
        let header = headerID(message.rfcMessageID)
        let identity: ThreadNode = if containers == .labels { .message(message.id) }
            else if let header { .header(header) }
            else { .message(message.id) }
        let thread = message.threadID.flatMap { $0.rawValue.isEmpty ? nil : $0 }
        let node = thread.map(ThreadNode.thread) ?? identity
        if thread == nil {
            // References connect branches even if their common ancestor is not in the results.
            for reference in message.references + [message.inReplyTo].compactMap({ $0 }) {
                if let parent = headerID(reference) { links.join(node, .header(parent)) }
            }
        }
        if let position = positions[identity] {
            // An old copy may lack the thread that a fresh one has.
            if unique[position].message.threadID == nil, thread != nil { unique[position] = (message, node) }
        } else {
            positions[identity] = unique.count
            unique.append((message, node))
        }
    }

    var groups: [[Int]] = []
    var groupPositions: [ThreadNode: Int] = [:]
    for index in unique.indices {
        let root = links.root(unique[index].node)
        if let position = groupPositions[root] {
            groups[position].append(index)
        } else {
            groupPositions[root] = groups.count
            groups.append([index])
        }
    }

    let isRanked = order == .relevance
        && (!terms.isEmpty || participant?.isEmpty == false || !context.semantic.isEmpty)
    let candidates = unique.map(\.message)
    let scores = isRanked
        ? rankMessages(candidates, terms: terms, participant: participant, context: context)
        : [Double](repeating: 0, count: candidates.count)

    let rows = groups.map { group -> (best: Int, score: Double, matches: [Int]) in
        let matches = group.stableSorted { candidates[$0].date > candidates[$1].date }
        var best = matches[0]
        for candidate in matches.dropFirst() where scores[candidate] > scores[best] { best = candidate }
        return (best, scores[best], matches)
    }.stableSorted { candidates[$0.matches[0]].date > candidates[$1.matches[0]].date }

    let top = rows.indices.filter { rows[$0].score > 0 }.stableSorted { rows[$0].score > rows[$1].score }.prefix(3)
    let rest = rows.indices.filter { !top.contains($0) }
    return (top + rest).enumerated().map { position, index in
        SearchThread(message: candidates[rows[index].best], matches: rows[index].matches.map { candidates[$0] },
                     isTop: position < top.count)
    }
}

private enum ThreadNode: Hashable {
    case thread(RemoteThreadID)
    case header(String)
    case message(RemoteMessageID)
}

/// Disjoint sets with path compression.
private struct ThreadLinks {
    private var parents: [ThreadNode: ThreadNode] = [:]

    mutating func root(_ node: ThreadNode) -> ThreadNode {
        var current = node
        while let parent = parents[current] { current = parent }
        if current != node { parents[node] = current }
        return current
    }

    mutating func join(_ a: ThreadNode, _ b: ThreadNode) {
        let left = root(a), right = root(b)
        if left != right { parents[left] = right }
    }
}

/// Message-ID without angle brackets and spaces: providers return it either way.
private func headerID(_ value: String?) -> String? {
    guard let value else { return nil }
    var id = SearchText.trim(value)
    if id.hasPrefix("<") { id.removeFirst() }
    if id.hasSuffix(">") { id.removeLast() }
    id = SearchText.trim(id)
    return id.isEmpty ? nil : id
}
