import Foundation
import Observation
import ZestCore
import ZestEngine
import ZestSearch
import ZestStore

/// The mailing lists and bulk senders of one mailbox: how much each sends, leaving them and cleaning up after them.
///
/// The rules of leaving are those of the bar in the reader (`UnsubscribeModel`): only a request the sender vouches for goes
/// out at once, everything else asks first. With several lists chosen, those that ask do it in their own rows.
@Observable @MainActor
final class SubscriptionsModel {
    enum Sort: CaseIterable { case recent, total, unread, last }

    enum Step: Equatable {
        case working
        /// The user has to agree: to a message to this address, or to a request to this host nobody vouches for.
        case asking(isMail: Bool, destination: String)
        /// The page is open in the browser. Only the user knows what came of it.
        case onPage(String)
        case failed(String, page: URL?)
    }

    /// nil: not read yet.
    private(set) var lists: [MailSubscription]?
    private(set) var coverage = ListCoverage()
    /// The rows with something going on. What has already come of it is in the subscription itself.
    private(set) var steps: [String: Step] = [:]
    var filter = ""
    private(set) var sort = Sort.recent
    /// Lists chosen for an action on all of them. Some may be gone or hidden by the filter: see `chosen`.
    private(set) var marked: Set<String> = []

    /// Refusing mail from a sender altogether, or taking it again if they are blocked. nil: there is no such button.
    var blockSender: ((MailSubscription) -> Void)?
    /// Opens the page of a list. Replaceable for checks.
    @ObservationIgnored var openPage: (URL) -> Void = { ExternalLinks.open($0) }

    private static let noLink = "The message has no link that works."
    private unowned let session: MailSession
    /// Lists to be cleaned up as soon as the user has left them.
    @ObservationIgnored private var deletesAfter: Set<String> = []
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    init(session: MailSession) { self.session = session }

    /// The window is open. The lists are counted only while somebody looks at them.
    func start() {
        guard tasks.isEmpty else { return }
        let store = session.store, account = session.accountID
        tasks = [
            Task { [weak self] in
                do {
                    for try await lists in store.subscriptions(of: account).values {
                        guard let self, !Task.isCancelled else { return }
                        self.lists = lists
                    }
                } catch {}
            },
            Task { [weak self] in
                do {
                    for try await coverage in store.listCoverage(of: account).values {
                        guard let self, !Task.isCancelled else { return }
                        self.coverage = coverage
                    }
                } catch {}
            },
        ]
    }

    func stop() {
        for task in tasks { task.cancel() }
        tasks = []
    }

    // MARK: - The table

    /// The rows on the screen.
    var shown: [MailSubscription] {
        let words = SearchText.fold(filter).split(separator: " ")
        let found = (lists ?? []).filter { list in
            let text = SearchText.fold("\(list.sender.name ?? "") \(list.sender.email) \(list.id)")
            return words.allSatisfy { text.contains($0) }
        }
        func before(_ a: MailSubscription, _ b: MailSubscription) -> Bool {
            let (x, y) = switch sort {
            case .recent: (a.recentCount, b.recentCount)
            case .total: (a.messageCount, b.messageCount)
            case .unread: (a.unreadCount, b.unreadCount)
            case .last: (0, 0)
            }
            if x != y { return x > y }
            return a.lastDate == b.lastDate ? a.id < b.id : a.lastDate > b.lastDate
        }
        return found.sorted(by: before)
    }

    func sort(by sort: Sort) { self.sort = sort }

    /// The marked lists that are on the screen: an action must not touch what the user does not see.
    var chosen: [MailSubscription] { shown.filter { marked.contains($0.id) } }

    func toggle(_ list: MailSubscription) { if marked.remove(list.id) == nil { marked.insert(list.id) } }
    func markAll(_ isMarked: Bool) { marked = isMarked ? Set(shown.map(\.id)) : [] }

    /// It is still possible, or worth trying again: mail keeps coming.
    func canUnsubscribe(from list: MailSubscription) -> Bool {
        list.latestOffering != nil && (list.unsubscribed == nil || list.countSinceUnsubscribed > 0)
    }

    func isBlocked(_ list: MailSubscription) -> Bool { session.senderKey(list.sender).map(session.isBlocked) ?? false }

    // MARK: - Cleaning up

    func archiveAll(_ lists: [MailSubscription]) { cleanUp(lists, delete: false) }
    func deleteAll(_ lists: [MailSubscription]) { cleanUp(lists, delete: true) }

    private func cleanUp(_ lists: [MailSubscription], delete: Bool) {
        guard !lists.isEmpty else { return }
        let session = session
        Task {
            var ids: [MessageID] = []
            do {
                for list in lists { ids += try await session.store.messages(ofList: list.id, account: session.accountID, onlyInInbox: !delete).fetch() }
            } catch { return session.showNotice(ErrorText.describe(error)) }
            guard !ids.isEmpty else { return }
            if let open = session.selectedMessageID, ids.contains(open) { session.closeMessage() }
            let count = ids.count == 1 ? "1 message" : "\(ids.count.formatted()) messages"
            if delete {
                session.perform(.trash(ids), undoTitle: "Move to Trash", done: "\(count) moved to Trash")
            } else {
                session.perform(.archive(ids), undoTitle: "Archive", done: "\(count) archived")
            }
            marked.subtract(lists.map(\.id))
        }
    }

    // MARK: - Leaving

    /// - Parameter thenDelete: everything from a list goes to Trash once the user has left it, and stays if that fails.
    func unsubscribe(from lists: [MailSubscription], thenDelete: Bool = false) {
        let lists = lists.filter { canUnsubscribe(from: $0) && steps[$0.id] != .working }
        for list in lists {
            steps[list.id] = .working
            if thenDelete { deletesAfter.insert(list.id) } else { deletesAfter.remove(list.id) }
        }
        Task {
            var left: [MailSubscription] = []
            // One by one: each may have to be downloaded first.
            for list in lists where await begin(list, isOnlyOne: lists.count == 1) { left.append(list) }
            // Together, so that one Undo brings everything back.
            deleteIfAsked(left)
        }
    }

    /// The offer is in the message itself, which may not be downloaded yet.
    /// - Returns: true if the user has left the list.
    private func begin(_ list: MailSubscription, isOnlyOne: Bool) async -> Bool {
        guard let message = list.latestOffering else { return false }
        do {
            guard let offer = try await session.engine.unsubscribeOffer(of: message) else {
                steps[list.id] = .failed(Self.noLink, page: nil)
                return false
            }
            switch offer.method {
            case nil: steps[list.id] = .failed(Self.noLink, page: nil)
            case .oneClick(_, needsConfirmation: false): return await send(list, message)
            case let .oneClick(url, _): steps[list.id] = .asking(isMail: false, destination: url.host() ?? "")
            case let .mail(url): steps[list.id] = .asking(isMail: true, destination: UnsubscribeModel.address(url))
            case let .page(url):
                // Several browser windows at once are not what anybody wants: the others wait for a click.
                if isOnlyOne { goToPage(list, url) } else { steps[list.id] = .failed("This list can only be left on its page.", page: url) }
            }
        } catch {
            steps[list.id] = .failed(ErrorText.describe(error), page: nil)
        }
        return false
    }

    /// The user has agreed.
    func confirm(_ list: MailSubscription) {
        guard case .asking = steps[list.id], let message = list.latestOffering else { return }
        steps[list.id] = .working
        Task { if await send(list, message) { deleteIfAsked([list]) } }
    }

    private func send(_ list: MailSubscription, _ message: MessageID) async -> Bool {
        do {
            guard try await session.engine.unsubscribe(from: message) != nil else { return false }
            steps[list.id] = nil
            return true
        } catch {
            let offer = (try? await session.store.unsubscribe(of: message).fetch())??.offer
            steps[list.id] = .failed(ErrorText.describe(error), page: offer?.web)
            return false
        }
    }

    func goToPage(_ list: MailSubscription, _ url: URL) {
        openPage(url)
        steps[list.id] = .onPage(url.host() ?? "")
    }

    /// The user says the page did it.
    func confirmPage(_ list: MailSubscription) {
        guard let message = list.latestOffering else { return }
        Task {
            do {
                try await session.engine.markUnsubscribed(from: message)
                steps[list.id] = nil
                deleteIfAsked([list])
            } catch {
                steps[list.id] = .failed(ErrorText.describe(error), page: nil)
            }
        }
    }

    func dismiss(_ list: MailSubscription) {
        steps[list.id] = nil
        deletesAfter.remove(list.id)
    }

    func willDelete(_ list: MailSubscription) -> Bool { deletesAfter.contains(list.id) }

    private func deleteIfAsked(_ lists: [MailSubscription]) {
        let asked = lists.filter { deletesAfter.remove($0.id) != nil }
        deleteAll(asked)
    }
}
