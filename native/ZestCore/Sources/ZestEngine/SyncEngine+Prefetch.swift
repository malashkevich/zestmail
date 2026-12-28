import Foundation
import ZestCore
import ZestMime
import ZestStore

// Message bodies in advance, so that a message opens without a request to the server.
//
// First what is next to the open message (`prefetch(around:in:)`), then the mailbox on the screen, then Inbox: the newest
// messages of each, unread ones first. New requests start only while the user is waiting for no body.
extension SyncEngine {
    /// One body on its way.
    struct Prefetch {
        var urgency: FetchUrgency
        var started: ContinuousClock.Instant
        var task: Task<Void, Never>
    }

    // MARK: - For the interface

    /// The user is at this message: loads the bodies of its neighbours, the nearest first, before everything else that is
    /// loaded in advance. Returns at once; the bodies arrive in the database.
    ///
    /// Call it every time another message is opened. A new call replaces the previous one: what it has not started loading
    /// yet is dropped, the user has walked on.
    /// - Parameter order: the messages of the list on the screen, in its order. Only the interface knows it: sections, tabs,
    ///   search results. If the message is not among them, nothing is loaded.
    public func prefetch(around message: MessageID, in order: [MessageID]) {
        nearbyQueue = []
        switch status.connection {
        case .offline, .rateLimited, .authenticationRequired: return
        case .idle, .online: break
        }
        guard isRunning, !prefetchInterrupted, configuration.prefetchReach > 0, let index = order.firstIndex(of: message) else { return }
        for step in 1...configuration.prefetchReach {
            nearbyQueue += [index + step, index - step].filter(order.indices.contains).map { order[$0] }
        }
        continuePrefetch()
    }

    // MARK: - What to load

    /// Looks through the mailboxes again: something has changed in them, or the user has gone to another one.
    func schedulePrefetch() {
        scheduleListCheck()
        guard isRunning, configuration.prefetchCount > 0 else { return }
        prefetchInterrupted = false
        wantsExamination = true
        guard prefetchPlan == nil else {
            plansAgain = true
            return
        }
        prefetchPlan = Task(priority: .utility) {
            repeat {
                plansAgain = false
                await planPrefetch()
            } while plansAgain && !Task.isCancelled
            prefetchPlan = nil
            continuePrefetch()
        }
    }

    private func planPrefetch() async {
        var ids: [MessageID] = []
        // Drafts get a new id with every save, and they open in a window of their own.
        if let viewedMailbox, let role = try? await store.mailbox(viewedMailbox).fetch().map(\.role), role != .inbox, role != .drafts {
            ids += (try? await store.messagesWithoutBody(newest: configuration.prefetchOpenCount, in: viewedMailbox)) ?? []
        }
        if let inbox = try? await store.mailbox(of: account, role: .inbox).fetch() {
            let known = Set(ids)
            ids += ((try? await store.messagesWithoutBody(newest: configuration.prefetchCount, in: inbox.id)) ?? []).filter { !known.contains($0) }
        }
        // The connection may have been lost while the database was being read.
        guard isRunning, !prefetchInterrupted else { return }
        prefetchQueue = ids
    }

    /// Whether there is something to load in advance right now.
    var isPrefetching: Bool { prefetchPlan != nil || !prefetchQueue.isEmpty || !nearbyQueue.isEmpty || !prefetching.isEmpty }

    // MARK: - Loading

    /// Starts as many requests as there is room for. Called whenever the room or the queues may have changed.
    func continuePrefetch() {
        guard isRunning, userLoads == 0 else { return }
        let limit = max(configuration.prefetchConcurrency ?? capabilities.prefetchConcurrency, 1)
        func running(_ urgency: FetchUrgency) -> Int { prefetching.values.count { $0.urgency == urgency } }
        // Neighbours have room of their own: the others may be waiting for the server's quota for a long time.
        while running(.nearby) < limit, let id = next(&nearbyQueue) { startPrefetch(id, .nearby) }
        while running(.nearby) == 0, running(.ahead) < limit, let id = next(&prefetchQueue) { startPrefetch(id, .ahead) }
        guard prefetching.isEmpty, prefetchPlan == nil else { return }
        saveSoon()
        examineOldMail()
    }

    private func next(_ queue: inout [MessageID]) -> MessageID? {
        while !queue.isEmpty {
            let id = queue.removeFirst()
            if prefetching[id] == nil, bodyLoads[id] == nil, unsavedBodies[id] == nil,
               prefetchFailures[id, default: 0] < Self.maxPrefetchFailures { return id }
        }
        return nil
    }

    private func startPrefetch(_ id: MessageID, _ urgency: FetchUrgency) {
        let task = Task(priority: urgency == .nearby ? .userInitiated : .utility) {
            await prefetchBody(id, urgency)
            prefetching[id] = nil
            continuePrefetch()
            saveIfDue(after: urgency)
        }
        prefetching[id] = Prefetch(urgency: urgency, started: .now, task: task)
    }

    private func prefetchBody(_ id: MessageID, _ urgency: FetchUrgency) async {
        // The message may be gone, moved or loaded by now.
        guard let target = try? await store.bodyTarget(id, account: account), target.state == .none, let remoteID = target.remoteID,
              target.size ?? 0 <= configuration.prefetchMaxSize else { return }
        do {
            let raw = try await call { [backend] in try await backend.fetchRaw(remoteID, urgency: urgency) }
            prefetchTroubles = 0
            let body = DownloadedBody(message: id, raw: raw, content: await Self.parse(raw))
            try Task.checkCancellation()
            guard bodyLoads[id] == nil else {
                return await handOver(body)
            }
            unsavedBodies[id] = body
            if unsavedSince == nil { unsavedSince = .now }
        } catch {
            prefetchFailed(id, error)
        }
    }

    /// The user has opened the message while it was on its way.
    private func handOver(_ body: DownloadedBody) async {
        do {
            try await saveNow(body)
            finishWaiting(for: body.message, with: .success(()))
        } catch EngineError.unreadableMessage {
            finishWaiting(for: body.message, with: .failure(EngineError.unreadableMessage))
        } catch {
            // The user's own request goes on and will tell what is wrong.
        }
    }

    // MARK: - Failures

    /// After so many the message is not loaded in advance until the next launch. Opening it is still an attempt.
    private static let maxPrefetchFailures = 2
    /// After so many in a row the server is left alone, not only the message.
    private static let maxPrefetchTroubles = 3

    private func prefetchFailed(_ id: MessageID, _ error: any Error) {
        switch Failure(error) {
        case .cancelled: return
        case .offline, .rateLimited, .authentication: interruptPrefetch()
        case .transient:
            prefetchFailures[id, default: 0] += 1
            prefetchTroubles += 1
            if prefetchTroubles >= Self.maxPrefetchTroubles { interruptPrefetch() }
        case .permanent(let failure):
            // Not found: it may have been moved, and the synchronization will bring its new id.
            prefetchFailures[id, default: 0] += failure.code == .notFound ? 1 : Self.maxPrefetchFailures
        }
    }

    /// Until the next successful synchronization or a message opened by the user.
    private func interruptPrefetch() {
        prefetchQueue = []
        nearbyQueue = []
        prefetchTroubles = 0
        prefetchInterrupted = true
    }

    // MARK: - Saving

    /// Saves a body the user is waiting for, without the others.
    func saveNow(_ body: DownloadedBody) async throws {
        let gone = try await store.saveBodies([body], account: account)
        unsavedBodies[body.message] = nil
        if !gone.isEmpty { throw StoreError.messageNotFound }
        if body.content == nil { throw EngineError.unreadableMessage }
    }

    private func saveIfDue(after urgency: FetchUrgency) {
        // Neighbours are about to be opened, so they don't wait for a full batch, only for each other.
        let areNeighboursReady = urgency == .nearby && nearbyQueue.isEmpty && !prefetching.values.contains { $0.urgency == .nearby }
        // What is being saved right now is not a part of the next batch.
        let waiting = unsavedBodies.values.filter { !beingSaved.contains($0.message) }
        guard areNeighboursReady || waiting.count >= configuration.prefetchBatchCount
            || unsavedSince.map({ $0 + configuration.prefetchBatchAge <= .now }) == true
            || waiting.reduce(0, { $0 + $1.raw.count }) >= configuration.prefetchBatchBytes else { return }
        saveSoon()
    }

    private func saveSoon() {
        guard !unsavedBodies.isEmpty else { return }
        guard saveTask == nil else {
            savesAgain = true
            return
        }
        saveTask = Task(priority: .utility) {
            repeat {
                savesAgain = false
                await saveUnsavedBodies()
            } while savesAgain
            saveTask = nil
            // The last bodies may have come during the saving.
            continuePrefetch()
        }
    }

    /// The bodies stay in `unsavedBodies` until they are in the database, so that a message opened in between finds its body.
    func saveUnsavedBodies() async {
        guard !unsavedBodies.isEmpty else { return }
        let batch = Array(unsavedBodies.values)
        beingSaved = Set(batch.map(\.message))
        unsavedSince = nil
        defer { beingSaved = [] }
        do {
            try await store.saveBodies(batch, account: account)
        } catch {
            // The disk is full or the like: don't download the same again and again.
            for body in batch { prefetchFailures[body.message, default: 0] += 1 }
        }
        for body in batch { unsavedBodies[body.message] = nil }
    }

    // MARK: - Mail loaded by earlier versions

    private func examineOldMail() {
        guard wantsExamination, examineTask == nil else { return }
        wantsExamination = false
        examineTask = Task(priority: .utility) {
            await examineOldBodies()
            await examineOldHeaders()
            examineTask = nil
        }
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
}
