import Foundation
import ZestCore
import ZestMime
import ZestStore

// Message bodies: loading on demand and in advance.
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
        defer { userLoads -= 1 }
        try await awaitBody(message)
    }

    // MARK: - Shared loading

    private func awaitBody(_ id: MessageID) async throws {
        if try await store.bodyTarget(id, account: account).state == .loaded { return }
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
        let task = Task {
            let result: Result<Void, any Error>
            do {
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
        try await store.saveBody(raw: raw, content: content, message: id, account: account)
        if content == nil { throw EngineError.unreadableMessage }
    }

    /// Parsing is off the actor: a large message must not delay synchronization. nil means the message could
    /// not be parsed.
    @concurrent
    private static func parse(_ raw: Data) async -> BodyContent? {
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

    /// Bodies loaded by a version that did not look for invitations are looked through once, newest first.
    private func examineOldBodies() async {
        while !Task.isCancelled, let batch = try? await store.unexaminedBodies(account: account, limit: 50), !batch.isEmpty {
            for (message, file) in batch {
                guard !Task.isCancelled else { return }
                let calendar = await Self.calendarPart(of: file)
                do { try await store.saveInvitation(calendar, message: message, account: account) } catch { return }
            }
        }
    }

    @concurrent
    private static func calendarPart(of file: URL) async -> String? {
        guard let raw = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        // Parsing takes much longer than this search, and few messages pass it.
        let marks = ["text/calendar", "TEXT/CALENDAR", "Text/Calendar", "application/ics", ".ics", ".ICS"]
        guard marks.contains(where: { raw.range(of: Data($0.utf8)) != nil }) else { return nil }
        return (try? MimeParser.parse(raw))?.calendar
    }

    // MARK: - Loading in advance

    /// Load the bodies of the newest Inbox messages. Yields to loads the user is waiting for.
    func schedulePrefetch() {
        scheduleListCheck()
        guard isRunning, configuration.prefetchCount > 0 else { return }
        guard prefetchTask == nil else {
            prefetchAgain = true
            return
        }
        prefetchAgain = false
        prefetchTask = Task(priority: .utility) {
            await prefetch()
            await examineOldBodies()
            await examineOldHeaders()
            prefetchTask = nil
            if prefetchAgain { schedulePrefetch() }
        }
    }

    private func prefetch() async {
        guard let inbox = try? await store.mailbox(of: account, role: .inbox).fetch(),
              let ids = try? await store.messagesWithoutBody(newest: configuration.prefetchCount, in: inbox.id) else { return }
        prefetchQueue = ids.filter { !prefetchSkip.contains($0) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<max(configuration.prefetchConcurrency, 1) {
                group.addTask(priority: .utility) { await self.prefetchWorker() }
            }
        }
    }

    private func prefetchWorker() async {
        while !Task.isCancelled, !prefetchQueue.isEmpty {
            if userLoads > 0 {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            let id = prefetchQueue.removeFirst()
            do {
                try await awaitBody(id)
            } catch {
                switch Failure(error) {
                case .offline, .rateLimited, .authentication, .cancelled:
                    // We will continue after the next successful synchronization.
                    prefetchQueue = []
                case .transient, .permanent:
                    // Don't try this message in advance any more; there will be an attempt when it is opened.
                    prefetchSkip.insert(id)
                }
            }
        }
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
