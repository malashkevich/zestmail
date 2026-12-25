import Foundation
import ZestCore

extension ImapBackend {
    static let searchPageSize = 50
    /// The newest results of one folder; more than this nobody scrolls through.
    private static let maxPerFolder = 500

    public func search(_ query: RemoteQuery, page: PageToken?) async throws -> SearchPage {
        guard let criteria = SearchTerms.criteria(query) else { return SearchPage(ids: []) }
        if let page {
            // IMAP has no search pages, so the found ids are kept until the next search
            let parts = page.rawValue.split(separator: ":").map(String.init)
            guard parts.count == 2, let offset = Int(parts[1]), offset >= 0, let ids = await searches.results(parts[0]) else {
                throw BackendError.server(status: 400, message: "The search has expired")
            }
            return Self.searchPage(ids, token: parts[0], from: offset)
        }
        let ids = try await reportingErrors {
            try await self.connections.foreground.run { work in
                let folders = Self.searched(try await self.folders(work), query, isGmail: self.credentials.settings.isGmail)
                if query.places.count == 1, folders.isEmpty { throw BackendError.notFound }
                var found: [(id: RemoteMessageID, date: Date)] = []
                for folder in folders where !folder.isMissing {
                    let selection: ImapSelection
                    do { selection = try await work.reopen(folder.path) } catch ImapFailure.folderMissing { continue }
                    guard selection.messages > 0 else { continue }
                    let uids = try await self.search(criteria, work).highest(Self.maxPerFolder)
                    guard !uids.isEmpty else { continue }
                    for arrival in try await work.session.arrivals(of: uids) {
                        found.append((ImapMessageKey(folder: folder.path, validity: selection.uidValidity, uid: arrival.uid).id,
                                      ImapMapping.date(sent: arrival.sent, received: arrival.received)))
                    }
                }
                return found.sorted { $0.date > $1.date }.map(\.id)
            }
        }
        return Self.searchPage(ids, token: await searches.keep(ids), from: 0)
    }

    private static func searchPage(_ ids: [RemoteMessageID], token: String, from offset: Int) -> SearchPage {
        let end = min(offset + searchPageSize, ids.count)
        return SearchPage(ids: offset < end ? Array(ids[offset..<end]) : [], nextToken: end < ids.count ? PageToken("\(token):\(end)") : nil)
    }

    /// Without a folder: everywhere except Trash and Junk. Folders that only show messages of other folders would
    /// give the same message twice.
    private static func searched(_ folders: [ImapFolder], _ query: RemoteQuery, isGmail: Bool) -> [ImapFolder] {
        let folders = folders.filter { !query.excludedMailboxes.contains($0.id) }
        // A message is in one folder, so it cannot be in two at once.
        if let place = query.places.first { return query.places.count == 1 ? folders.filter { $0.id == place } : [] }
        if isGmail, let all = folders.first(where: { $0.role == .archive }) { return [all] }
        return folders.filter { ![.trash, .junk, .flagged, .all].contains($0.role) }
    }

    /// Some servers refuse complex queries; the plainest one finds more than needed, and the caller checks the rest.
    private func search(_ criteria: SearchTerms.Criteria, _ work: ImapWork) async throws -> IndexSet {
        do {
            return try await work.session.search(.and([.undeleted, criteria.exact]))
        } catch let failure as ImapFailure where !failure.breaksSession && failure != .charsetUnsupported {
            return try await work.session.search(criteria.simple)
        }
    }
}

enum SearchTerms {
    struct Criteria: Sendable, Equatable {
        var exact: ImapSearch
        /// One word anywhere in the message.
        var simple: ImapSearch
    }

    /// nil for an empty query.
    static func criteria(_ query: RemoteQuery) -> Criteria? {
        let words = split(query.text)
        var parts = words.map { ImapSearch.text($0) }
        let email = query.participant.map { clean($0.email) } ?? ""
        if let role = query.participant?.role, !email.isEmpty {
            switch role {
            case .from: parts.append(.from(email))
            case .to: parts.append(.to(email))
            case .cc: parts.append(.cc(email))
            case .with: parts.append(.or(.from(email), .or(.to(email), .cc(email))))
            }
        }
        let conditions = query.conditions.compactMap(criterion)
        parts += conditions
        // A folder alone is a query too: everything in it.
        guard !parts.isEmpty || !query.mailboxes.isEmpty || !query.conditions.isEmpty else { return nil }
        let word = email.isEmpty ? words.max { $0.count < $1.count } : email
        return Criteria(exact: parts.isEmpty ? .all : parts.count == 1 ? parts[0] : .and(parts),
                        simple: word.map(ImapSearch.text) ?? conditions.first { isSimple($0) } ?? .undeleted)
    }

    /// Every server understands these.
    private static func isSimple(_ search: ImapSearch) -> Bool {
        switch search {
        case .and, .or, .not, .header: false
        default: true
        }
    }

    /// The IMAP key for a condition, or a wider one; nil if there is none.
    static func criterion(_ condition: SearchCondition) -> ImapSearch? {
        func matching(_ search: ImapSearch) -> ImapSearch { condition.isNegated ? .not(search) : search }
        func either(_ parts: [ImapSearch]) -> ImapSearch? { parts.dropLast().reversed().reduce(parts.last) { rest, part in rest.map { .or(part, $0) } } }
        switch condition.test {
        case let .person(names, role):
            let keys = names.map(clean).filter { !$0.isEmpty }.flatMap { name -> [ImapSearch] in
                switch role {
                case .from: [.from(name)]
                case .to: [.to(name)]
                case .cc: [.cc(name)]
                case .with: [.from(name), .to(name), .cc(name)]
                }
            }
            return either(keys).map(matching)
        case .subject(let text): return clean(text).isEmpty ? nil : matching(.subject(clean(text)))
        case .text(let text): return clean(text).isEmpty ? nil : matching(.text(clean(text)))
        case .isUnread: return condition.isNegated ? .seen : .unseen
        case .isFlagged: return condition.isNegated ? .unflagged : .flagged
        case .local: return nil
        case .hasAttachment, .filename:
            // IMAP has no such key. A message with files is nearly always "mixed" or a file itself; the opposite is not
            // true, so there is nothing to ask for a message without them. The names of files cannot be asked for at all.
            return condition.isNegated ? nil : .or(.header("Content-Type", "multipart/mixed"), .header("Content-Type", "application/"))
        case let .date(from, until):
            // The server compares days in its own time zone, which can be a day off either way; "before" does not include
            // its day. The date of a message here is when it was sent, but not later than it arrived.
            let day: TimeInterval = 86400
            func early(_ date: Date) -> ImapSearch { .or(.before(date + 2 * day), .sentBefore(date + 2 * day)) }
            func late(_ date: Date) -> ImapSearch { .since(date - day) }
            if condition.isNegated { return either([from.map(early), until.map(late)].compactMap { $0 }) }
            let parts = [from.map(late), until.map(early)].compactMap { $0 }
            return parts.count > 1 ? .and(parts) : parts.first
        }
    }

    /// Words, and phrases in double quotes.
    static func split(_ text: String) -> [String] {
        text.split(separator: "\"", omittingEmptySubsequences: false).enumerated().flatMap { index, piece in
            index % 2 == 1 ? [clean(String(piece))] : piece.split(whereSeparator: \.isWhitespace).map { clean(String($0)) }
        }.filter { !$0.isEmpty }
    }

    private static func clean(_ text: String) -> String {
        String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
            .trimmingCharacters(in: .whitespaces)
    }
}

/// The results of the last few searches, for their next pages.
actor SearchResults {
    private var kept: [(token: String, ids: [RemoteMessageID])] = []

    func keep(_ ids: [RemoteMessageID]) -> String {
        let token = UUID().uuidString
        kept.append((token, ids))
        if kept.count > 4 { kept.removeFirst() }
        return token
    }

    func results(_ token: String) -> [RemoteMessageID]? { kept.first { $0.token == token }?.ids }
}
