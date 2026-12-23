import ZestAuth
import ZestCore
import Foundation

// A small message goes in an ordinary JSON request: { raw: base64url }. The message limit of messages.send and
// drafts.* is 35 MB (36,700,160 bytes, maxSize in the discovery document) for uploads through /upload; the
// limit of the JSON request itself is undocumented, and Google advises simple uploads up to 5 MB.
//
// A large message goes through /upload with uploadType=multipart: one multipart/related request, JSON with
// threadId and the message itself as message/rfc822 without a second encoding. There is no resuming
// (uploadType=resumable): a dropped connection means sending again, and the engine finds out the outcome of an
// interrupted send through findSent.

extension GmailBackend {
    static let maxMessageSize = 36_700_160
    /// Messages larger than this go through /upload.
    static let maxJSONMessageSize = 3_000_000
    /// How many of the latest sent messages to look through if Gmail did not find the message by Message-ID.
    static let sentLookback = 20

    /// For a message to land in a thread, Gmail requires not only threadId but also correct In-Reply-To /
    /// References and a matching subject; that is the job of whoever builds the message.
    ///
    /// Sending is not retried by itself if it is unknown whether the request arrived (5xx, connection dropped
    /// mid-request): a retry could send the message twice.
    public func send(_ rfc822: Data, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        let sent: GmailMessageList.Ref = try await upload("POST", "messages/send", rfc822, thread: thread?.rawValue,
                                                          isDraft: false, cost: GmailCost.send, repeatable: false)
        // Gmail silently puts the message into a new thread if the subject or References don't match
        let landed = thread == nil ? "new thread" : sent.threadId == thread?.rawValue ? "in the requested thread" : "NOT in the requested thread"
        GmailLog.event("sent \(sent.id): \(rfc822.count) B, \(landed)")
        return RemoteMessageID(sent.id)
    }

    /// First a search by Message-ID (rfc822msgid:). But the search index can lag and Gmail may replace the
    /// Message-ID with its own, so then we check the headers of the latest sent messages.
    public func findSent(rfcMessageID: String) async throws -> RemoteMessageID? {
        let found: GmailMessageList = try await get("messages", query: [
            ("maxResults", "1"), ("labelIds", "SENT"), ("q", "rfc822msgid:\(rfcMessageID)"),
        ], cost: GmailCost.messagesList, interactive: true)
        if let id = found.messages?.first?.id { return RemoteMessageID(id) }

        let recent: GmailMessageList = try await get("messages", query: [
            ("maxResults", String(Self.sentLookback)), ("labelIds", "SENT"),
        ], cost: GmailCost.messagesList, interactive: true)
        let names = ["Message-ID", OutgoingHeader.id]
        let query = [("format", "metadata")] + names.map { ("metadataHeaders", $0) }
        let matches = try await concurrentMap((recent.messages ?? []).map(\.id)) { id -> Bool in
            do {
                let message: GmailMessage = try await self.get("messages/\(URLEncoding.escape(id))", query: query,
                                                               cost: GmailCost.messageMetadata, interactive: true)
                return (message.payload?.headers ?? []).contains { header in
                    names.contains { $0.caseInsensitiveCompare(header.name ?? "") == .orderedSame }
                        && header.value?.contains(rfcMessageID) == true
                }
            } catch BackendError.notFound {
                return false
            }
        }
        return zip(recent.messages ?? [], matches).first { $0.1 }.map { RemoteMessageID($0.0.id) }
    }

    /// The draft is deleted, not the message: DELETE messages would require full access to the mail.
    public func deleteDraft(_ id: RemoteMessageID) async throws {
        guard let known = try await findDraft(messageID: id.rawValue) else { return }
        do {
            _ = try await send(GmailRequest(method: "DELETE", path: "drafts/\(URLEncoding.escape(known.draftID))",
                                            cost: GmailCost.draftDelete, interactive: true))
        } catch BackendError.notFound {}
        forget(known)
    }

    /// A Gmail draft has two ids: the permanent draft id and the id of the message inside, which changes on
    /// every write. The contract speaks in message ids, so we remember the draft id in memory, and if it is
    /// missing (after a restart) we look it up through drafts.list: 5 quota units per 500 drafts.
    ///
    /// If the draft is already gone, a new one is created: the user's text matters more.
    public func saveDraft(_ rfc822: Data, replacing: RemoteMessageID?,
                          replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        if let replacing, let known = try await findDraft(messageID: replacing.rawValue) {
            do {
                // Repeat threadId, otherwise a reply draft could fall out of its thread
                let draft: GmailDraft = try await upload("PUT", "drafts/\(URLEncoding.escape(known.draftID))", rfc822,
                                                         thread: known.threadID, isDraft: true,
                                                         cost: GmailCost.draftUpdate, repeatable: true)
                // The old message id stays in memory too: a retry after a dropped connection hits the same
                // draft
                return remember(draft)
            } catch BackendError.notFound {
                forget(known)
            }
        }
        let draft: GmailDraft = try await upload("POST", "drafts", rfc822, thread: thread?.rawValue, isDraft: true,
                                                 cost: GmailCost.draftCreate, repeatable: false)
        return remember(draft)
    }

    private func findDraft(messageID: String) async throws -> KnownDraft? {
        if let known = state.withLock({ $0.drafts[messageID] }) { return known }
        var pageToken: String?
        repeat {
            var query = [("maxResults", "500")]
            if let pageToken { query.append(("pageToken", pageToken)) }
            let list: GmailDraftList = try await get("drafts", query: query, cost: GmailCost.draftsList, interactive: true)
            if let draft = list.drafts?.first(where: { $0.message.id == messageID }) {
                _ = remember(draft)
                return KnownDraft(draftID: draft.id, threadID: draft.message.threadId)
            }
            pageToken = list.nextPageToken
        } while pageToken != nil
        return nil
    }

    private func remember(_ draft: GmailDraft) -> RemoteMessageID {
        let known = KnownDraft(draftID: draft.id, threadID: draft.message.threadId)
        state.withLock { $0.drafts[draft.message.id] = known }
        return RemoteMessageID(draft.message.id)
    }

    private func forget(_ known: KnownDraft) {
        state.withLock { state in state.drafts = state.drafts.filter { $0.value.draftID != known.draftID } }
    }

    private func upload<T: Decodable>(_ method: String, _ path: String, _ rfc822: Data, thread: String?, isDraft: Bool,
                                      cost: Int, repeatable: Bool) async throws -> T {
        guard rfc822.count <= Self.maxMessageSize else {
            throw BackendError.server(status: 413, message: "The message is larger than Gmail accepts (35 MB)")
        }
        let isLarge = rfc822.count > Self.maxJSONMessageSize
        let message = GmailOutgoingMessage(raw: isLarge ? nil : Base64URL.encode(rfc822), threadId: thread)
        let json = isDraft ? try Self.json(GmailDraftBody(message: message)) : try Self.json(message)
        var request = GmailRequest(method: method, path: path, body: json, cost: cost, interactive: true, repeatable: repeatable)
        if isLarge {
            let boundary = "zest-\(UUID().uuidString)"
            var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
            body.append(json)
            body.append(Data("\r\n--\(boundary)\r\nContent-Type: message/rfc822\r\n\r\n".utf8))
            body.append(rfc822)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            request.body = body
            request.contentType = "multipart/related; boundary=\(boundary)"
            request.query = [("uploadType", "multipart")]
            request.isUpload = true
        }
        do {
            return try Self.decode(try await send(request))
        } catch BackendError.server(status: 413, message: _) {
            // The server sends an HTML page instead of an explanation.
            GmailLog.failure("\(method) \(path): \(rfc822.count) B is too large, upload=\(isLarge)")
            throw BackendError.server(status: 413, message: "The message is too large for Gmail. Use smaller attachments")
        }
    }
}

struct KnownDraft: Sendable, Equatable {
    var draftID: String
    var threadID: String?
}

struct GmailOutgoingMessage: Encodable, Sendable {
    /// nil means the message goes as a separate part of the request.
    var raw: String?
    var threadId: String?
}

struct GmailDraftBody: Encodable, Sendable {
    var message: GmailOutgoingMessage
}
