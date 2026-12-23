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
                let folders = Self.searched(try await self.folders(work), mailbox: query.mailbox, isGmail: self.credentials.settings.isGmail)
                if query.mailbox != nil, folders.isEmpty { throw BackendError.notFound }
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
    private static func searched(_ folders: [ImapFolder], mailbox: RemoteMailboxID?, isGmail: Bool) -> [ImapFolder] {
        if let mailbox { return folders.filter { $0.id == mailbox } }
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
        guard let first = parts.first else { return nil }
        return Criteria(exact: parts.count == 1 ? first : .and(parts),
                        simple: .text(email.isEmpty ? words.max { $0.count < $1.count } ?? "" : email))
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
