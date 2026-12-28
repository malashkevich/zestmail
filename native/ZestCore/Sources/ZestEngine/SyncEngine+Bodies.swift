import Foundation
import ZestCore
import ZestMime
import ZestStore

// Message bodies: loading on demand. Loading in advance is in SyncEngine+Prefetch.
extension SyncEngine {
    /// One load and everyone waiting for it.
    struct BodyLoad {
        var token: UUID
        var task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    }

    // MARK: - For the interface

    /// Loads the body and attachments if they are not there yet. The result is in `Store.message(_:)`.
    ///
    /// Simultaneous calls for one message share one request. Cancelling the task cancels the waiting at once,
    /// and the request itself only if nobody else is waiting for it. Does not queue behind background loading.
    public func loadBody(_ message: MessageID) async throws {
        userLoads += 1
        defer {
            userLoads -= 1
            continuePrefetch()
        }
        try await awaitBody(message)
        if prefetchInterrupted, status.connection == .online { schedulePrefetch() }
    }

    // MARK: - Shared loading

    private func awaitBody(_ id: MessageID) async throws {
        if try await store.bodyTarget(id, account: account).state == .loaded { return }
        if let body = unsavedBodies[id] { return try await saveNow(body) }
        let waiter = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // A cancellation before this line is seen here; after it, it comes through cancelWaiter, which
                // waits for its turn on the actor.
                guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                if bodyLoads[id] == nil { bodyLoads[id] = startBodyLoad(id) }
                bodyLoads[id]?.waiters[waiter] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiter, of: id) }
        }
    }

    private func startBodyLoad(_ id: MessageID) -> BodyLoad {
        let token = UUID()
        let deadline = prefetching[id].map { $0.started + configuration.prefetchGrace }
        let task = Task {
            let result: Result<Void, any Error>
            do {
                // It is on its way already. If it comes in time, `finishWaiting` answers.
                if let deadline { try await Task.sleep(until: deadline, clock: .continuous) }
                try await fetchBody(id)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            // If the load was cancelled, there may already be a new one for the same message.
            guard bodyLoads[id]?.token == token, let load = bodyLoads.removeValue(forKey: id) else { return }
            for waiter in load.waiters.values { waiter.resume(with: result) }
        }
        return BodyLoad(token: token, task: task)
    }

    /// The body has come another way. The request, if there is one, is left to end by itself: cancelling it could cost the
    /// backend its connection.
    func finishWaiting(for id: MessageID, with result: Result<Void, any Error>) {
        guard let waiters = bodyLoads[id]?.waiters else { return }
        bodyLoads[id]?.waiters = [:]
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    private func cancelWaiter(_ waiter: UUID, of id: MessageID) {
        guard let continuation = bodyLoads[id]?.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        if bodyLoads[id]?.waiters.isEmpty == true { bodyLoads.removeValue(forKey: id)?.task.cancel() }
    }

    private func fetchBody(_ id: MessageID) async throws {
        var target = try await store.bodyTarget(id, account: account)
        if target.state == .loaded { return }
        if target.remoteID == nil {
            // The message has just been moved; synchronization will bring the new id.
            try await refresh()
            target = try await store.bodyTarget(id, account: account)
        }
        guard let remoteID = target.remoteID else { throw EngineError.messageUnavailable }
        let raw: Data
        do {
            raw = try await call { [backend] in try await backend.fetchRaw(remoteID) }
        } catch BackendError.notFound {
            // It may have been moved in another client.
            try await refresh()
            guard let current = try? await store.bodyTarget(id, account: account).remoteID, current != remoteID else {
                throw EngineError.messageUnavailable
            }
            raw = try await call { [backend] in try await backend.fetchRaw(current) }
        }
        let content = await Self.parse(raw)
        try Task.checkCancellation()
        // Loading in advance may have been faster. Saving it again would draw the open message anew.
        if try await store.bodyTarget(id, account: account).state == .loaded { return }
        try await store.saveBody(raw: raw, content: content, message: id, account: account)
        if content == nil { throw EngineError.unreadableMessage }
    }

    /// Parsing is off the actor: a large message must not delay synchronization. nil means the message could
    /// not be parsed.
    @concurrent
    static func parse(_ raw: Data) async -> BodyContent? {
        guard let parsed = try? MimeParser.parse(raw) else { return nil }
        let text = parsed.text.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
        return BodyContent(
            html: parsed.html, text: parsed.text,
            searchText: text ?? parsed.html.map(PlainText.from(html:)) ?? "",
            preview: parsed.previewText(),
            parts: parsed.attachments.map {
                .init(id: $0.id, filename: $0.filename, mimeType: $0.mimeType, contentID: $0.contentID,
                      isInline: $0.isInline, data: $0.data)
            }, calendar: parsed.calendar, unsubscribe: parsed.unsubscribe.map(UnsubscribeOffer.init),
            list: ListHeaders(MessageHeaders(raw: raw)))
    }
}

extension ParsedMessage {
    /// A message from the database in the form `MessageRenderer` accepts. nil if the body is not loaded yet.
    ///
    /// Reads only the parts with a Content-ID from disk (images inside the HTML); for other attachments `data`
    /// is empty, their files are in `StoredAttachment.fileURL`.
    public init?(_ detail: MessageDetail) {
        guard let body = detail.body else { return nil }
        func parsed(_ addresses: [EmailAddress]) -> [ParsedAddress] {
            addresses.map { ParsedAddress(name: $0.name, email: $0.email) }
        }
        self.init(subject: detail.row.subject, from: parsed(detail.row.from), to: parsed(detail.row.to),
                  cc: parsed(detail.cc), date: detail.row.date, messageID: detail.rfcMessageID,
                  inReplyTo: detail.inReplyTo, references: detail.references, html: body.html, text: body.text,
                  attachments: body.attachments.map { part in
                      let data = part.contentID == nil ? nil : try? Data(contentsOf: part.fileURL)
                      return ParsedAttachment(id: part.partID, filename: part.filename, mimeType: part.mimeType,
                                              contentID: part.contentID, isInline: part.isInline, data: data ?? Data())
                  })
    }
}
