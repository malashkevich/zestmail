import Foundation
import ZestCore
import ZestMime
import ZestStore

// Leaving mailing lists. What the message offers is in `Store.unsubscribe(of:)`; which way is taken, and whether the user
// has to confirm it first, says `UnsubscribeOffer.method`.
extension SyncEngine {
    /// Leaves the list the message came from: with a request to the sender's server, or with a message from this account.
    /// Call it only after the user's click, and after a confirmation if the method needs one. Remembers the success.
    ///
    /// Nothing happens for a list whose only way is a page: open it in the browser and call `markUnsubscribed` once the
    /// user says they are done.
    ///
    /// Returns how it was done; nil: there is only a page. A failure is remembered too, see `MailSubscription.failure`.
    @discardableResult
    public func unsubscribe(from message: MessageID) async throws -> UnsubscribeWay? {
        do {
            return try await leave(message)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The request goes to the sender’s server: its troubles are not those of the mail server.
            let reason = error is OneClickRequest.Failure || error is URLError ? error.localizedDescription : Failure.describe(error)
            try? await store.saveUnsubscribeFailure(reason, listOf: message, account: account)
            throw error
        }
    }

    /// What the message offers, for a message that may not be downloaded yet: its body is loaded first, because whether the
    /// link can be trusted takes the whole header. nil: it offers nothing usable after all.
    public func unsubscribeOffer(of message: MessageID) async throws -> UnsubscribeOffer? {
        try await loadBody(message)
        return try await store.unsubscribe(of: message).fetch()?.offer
    }

    private func leave(_ message: MessageID) async throws -> UnsubscribeWay? {
        let method = try await offer(of: message).method
        switch method {
        case let .oneClick(url, _):
            try await configuration.sendOneClick(url)
            try await store.setUnsubscribed(.request, listOf: message, account: account)
            return .request
        case .mail(let url):
            guard let link = MailtoURL(url) else { throw EngineError.noRecipients }
            func addresses(_ list: [ParsedAddress]) -> [EmailAddress] { list.map { EmailAddress(name: $0.name, email: $0.email) } }
            // The link names the list's own addresses only; nobody else should learn of it.
            let content = DraftContent(to: addresses(link.to), subject: link.subject.isEmpty ? "unsubscribe" : link.subject, html: link.html ?? "")
            let draft = try await store.createDraft(content, account: account)
            do {
                _ = try await send(draft, undoDelay: .zero)
            } catch {
                try? await discardDraft(draft)
                throw error
            }
            try await store.setUnsubscribed(.mail, listOf: message, account: account)
            return .mail
        case .page, nil: return nil
        }
    }

    /// The user has left the list on its page, or takes that back (`false`): nothing is sent anywhere.
    public func markUnsubscribed(_ isUnsubscribed: Bool = true, from message: MessageID) async throws {
        try await store.setUnsubscribed(isUnsubscribed ? .page : nil, listOf: message, account: account)
    }

    private func offer(of message: MessageID) async throws -> UnsubscribeOffer {
        // Throws for a message of another account.
        _ = try await store.bodyTarget(message, account: account)
        guard let offer = try await store.unsubscribe(of: message).fetch()?.offer else { throw EngineError.messageUnavailable }
        return offer
    }

    /// Bodies loaded by a version that did not look for the offer are looked through once, newest first. Only the header
    /// of each file is read.
    func examineOldHeaders() async {
        while !Task.isCancelled, let batch = try? await store.bodiesWithoutUnsubscribeCheck(account: account, limit: 100), !batch.isEmpty {
            for (message, file) in batch {
                guard !Task.isCancelled else { return }
                let offer = await Self.offer(in: file)
                do { try await store.saveUnsubscribeOffer(offer, message: message, account: account) } catch { return }
            }
        }
    }

    @concurrent
    private static func offer(in file: URL) async -> UnsubscribeOffer? {
        guard let raw = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return ListUnsubscribe(MessageHeaders(raw: raw)).map(UnsubscribeOffer.init)
    }
}

extension UnsubscribeOffer {
    init(_ found: ListUnsubscribe) {
        let oneClick: OneClick = switch found.oneClick {
        case .unavailable: .unavailable
        case .unverified: .unverified
        case .verified: .verified
        }
        self.init(web: found.web, mail: found.mail, oneClick: oneClick, listID: found.listID)
    }
}
