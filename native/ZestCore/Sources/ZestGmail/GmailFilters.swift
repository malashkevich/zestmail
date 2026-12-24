import Foundation
import ZestAuth
import ZestCore

/// `users.settings.filters`: https://developers.google.com/workspace/gmail/api/guides/filter_settings
/// Creating and deleting need gmail.settings.basic; the scope for mail is enough only for reading them.
///
/// What a filter may do is taken from the examples of the guide: adding TRASH is "Delete the email", removing INBOX is
/// "Archive the email (skip the inbox)". Adding SPAM is not among them, so for Junk the filter only keeps the mail out of
/// Inbox, and the app moves it when it sees it. `criteria.from` is documented as a name or an address; nothing is said about
/// domains, so those are left to the app.
extension GmailBackend: FilterBackend {
    public func canBlock(_ sender: SenderKey) -> Bool { !sender.isDomain }

    public func block(_ sender: SenderKey, to place: BlockedMailPlace) async throws -> RemoteFilterID {
        guard canBlock(sender) else { throw Self.unsupported("Gmail filters are made for addresses only") }
        let filter = GmailFilter(criteria: .init(from: sender.rawValue),
                                 action: place == .trash ? .init(addLabelIds: ["TRASH"]) : .init(removeLabelIds: ["INBOX"]))
        // The answer to an earlier request may have been lost, and what Gmail says about a second equal filter is not
        // documented.
        let known: GmailFilterList = try Self.decode(try await send(GmailRequest(path: "settings/filters", cost: GmailCost.settings, needsOwnScope: true)))
        if let id = (known.filter ?? []).first(where: { $0.isSame(as: filter) })?.id { return RemoteFilterID(id) }
        let made: GmailFilter = try Self.decode(try await send(GmailRequest(
            method: "POST", path: "settings/filters", body: try Self.json(filter), cost: GmailCost.settingsChange,
            needsOwnScope: true, repeatable: false)))
        guard let id = made.id, !id.isEmpty else { throw BackendError.server(status: 200, message: "Unexpected response from Gmail") }
        return RemoteFilterID(id)
    }

    public func removeFilter(_ id: RemoteFilterID) async throws {
        do {
            _ = try await send(GmailRequest(method: "DELETE", path: "settings/filters/\(URLEncoding.escape(id.rawValue))",
                                            cost: GmailCost.settingsChange, needsOwnScope: true))
        } catch BackendError.notFound {}
    }
}

struct GmailFilterList: Decodable, Sendable { var filter: [GmailFilter]? }

struct GmailFilter: Codable, Sendable {
    /// The other criteria are here only to recognize a filter that is not ours.
    struct Criteria: Codable, Sendable, Equatable {
        var from: String?
        var to: String?
        var subject: String?
        var query: String?
        var negatedQuery: String?
        var hasAttachment: Bool?
        var size: Int?
    }
    struct Action: Codable, Sendable, Equatable {
        var addLabelIds: [String]?
        var removeLabelIds: [String]?
        var forward: String?
    }
    var id: String?
    var criteria: Criteria?
    var action: Action?

    func isSame(as other: GmailFilter) -> Bool {
        // An empty list and an absent one mean the same.
        func plain(_ action: Action?) -> Action {
            func list(_ labels: [String]?) -> [String]? { labels?.isEmpty == false ? labels?.sorted() : nil }
            return Action(addLabelIds: list(action?.addLabelIds), removeLabelIds: list(action?.removeLabelIds), forward: action?.forward)
        }
        return criteria == other.criteria && plain(action) == plain(other.action)
    }
}
