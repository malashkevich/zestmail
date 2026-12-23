import Foundation
import ZestCore

/// The mailbox's connections: one for what the user is waiting for, one for synchronization, so that opening a
/// message does not wait for the folder list. The third one, for IDLE, belongs to `ImapBackend+Events`.
final class ImapConnections: Sendable {
    let opener: ImapOpener
    let foreground: ImapLane
    let background: ImapLane

    init(credentials: ImapCredentials, transport: any ImapTransport, timing: ImapTiming) {
        opener = ImapOpener(credentials: credentials, transport: transport, timing: timing)
        foreground = ImapLane(opener: opener, timing: timing)
        background = ImapLane(opener: opener, timing: timing)
    }
}

struct ImapTiming: Sendable {
    /// Checks of all folders that IDLE does not cover.
    var pollInterval: Duration = .seconds(120)
    /// The same when the server has no IDLE.
    var pollIntervalWithoutIdle: Duration = .seconds(60)
    /// Servers drop a silent connection after half an hour, routers earlier.
    var idleWindow: Duration = .seconds(5 * 60)
    var reconnectBase: Duration = .seconds(1)
    var reconnectMax: Duration = .seconds(120)
    /// After a refused password, don't try again on our own for this long: repeated attempts lock mailboxes.
    var refusedPause: Duration = .seconds(300)
    /// A connection unused for this long is checked before use.
    var probeAfter: Duration = .seconds(60)
    var probeTimeout: Duration = .seconds(5)
    /// How long to look for the copy Gmail puts in Sent.
    var sentCopyDelays: [Duration] = [.zero, .milliseconds(500), .seconds(2)]
}

/// Opens connections and remembers a refused password.
actor ImapOpener {
    let credentials: ImapCredentials
    private let transport: any ImapTransport
    private let timing: ImapTiming
    private var refusedAt: ContinuousClock.Instant?

    init(credentials: ImapCredentials, transport: any ImapTransport, timing: ImapTiming) {
        self.credentials = credentials; self.transport = transport; self.timing = timing
    }

    func mailbox() async throws -> any ImapSession { try await open { try await self.transport.openMailbox(self.credentials) } }
    func submission() async throws -> any SmtpSession { try await open { try await self.transport.openSubmission(self.credentials) } }

    private func open<T: Sendable>(_ connect: @Sendable () async throws -> T) async throws -> T {
        if let refusedAt, refusedAt + timing.refusedPause > .now { throw ImapFailure.loginRefused("") }
        let start = ContinuousClock.now
        var attempt = 1
        while true {
            do {
                let opened = try await connect()
                refusedAt = nil
                return opened
            } catch {
                ImapLog.failure("connect: attempt \(attempt) failed, \(ImapLog.name(error))")
                if case ImapFailure.loginRefused = error { refusedAt = .now }
                // Some servers now and then close a connection before the greeting
                guard error as? ImapFailure == .connectionLost, attempt < 3, .now - start < .seconds(15) else { throw error }
                try await Task.sleep(for: .milliseconds(400 * attempt))
                attempt += 1
            }
        }
    }
}

/// A connection used by one operation at a time.
actor ImapLane {
    private let opener: ImapOpener
    private let timing: ImapTiming
    private var current: ImapWork?
    private var lastUsed = ContinuousClock.now
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(opener: ImapOpener, timing: ImapTiming) { self.opener = opener; self.timing = timing }

    /// Runs the operation on a live connection. If the connection drops, everything is repeated once on a new one, so
    /// `body` must be safe to repeat.
    func run<T: Sendable>(repeating: Bool = true, _ body: @Sendable (ImapWork) async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        var canRepeat = repeating
        while true {
            try Task.checkCancellation()
            let work = try await connected()
            do {
                let result = try await body(work)
                lastUsed = .now
                return result
            } catch {
                let failure = error as? ImapFailure
                var broken = failure?.breaksSession ?? (error is CancellationError)
                if !broken { broken = !(await work.session.isAlive) }
                if broken { await drop() }
                guard failure == .connectionLost, canRepeat, !Task.isCancelled else { throw error }
                canRepeat = false
                ImapLog.event("connection lost, repeating on a new one")
            }
        }
    }

    func close() async {
        await acquire()
        await drop()
        release()
    }

    private func connected() async throws -> ImapWork {
        if let current {
            if await current.session.isAlive, await isFresh(current) { return current }
            await drop()
        }
        let work = ImapWork(session: try await opener.mailbox())
        current = work
        return work
    }

    /// After sleep or a network change a connection can look alive and answer nothing.
    private func isFresh(_ work: ImapWork) async -> Bool {
        guard lastUsed + timing.probeAfter < .now else { return true }
        let session = work.session, timeout = timing.probeTimeout
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await session.noop()) != nil }
            group.addTask { try? await Task.sleep(for: timeout); return false }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }

    private func drop() async {
        let session = current?.session
        current = nil
        await session?.close()
    }

    private func acquire() async {
        if !isBusy { isBusy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
    }
}

/// A connection during one operation, with the memory of which folder is selected.
actor ImapWork {
    nonisolated let session: any ImapSession
    private var selected: (path: String, selection: ImapSelection)?

    init(session: any ImapSession) { self.session = session }

    /// Selects the folder unless it is selected already.
    func open(_ path: String) async throws -> ImapSelection {
        if let selected, selected.path == path { return selected.selection }
        return try await reopen(path)
    }

    /// Selects the folder again, to learn its present state.
    func reopen(_ path: String) async throws -> ImapSelection {
        selected = nil
        let selection = try await session.select(path)
        selected = (path, selection)
        return selection
    }

    func resync(_ path: String, uidValidity: UInt32, modSeq: UInt64) async throws -> ImapResync {
        selected = nil
        let result = try await session.resync(path, uidValidity: uidValidity, modSeq: modSeq)
        selected = (path, result.selection)
        return result
    }
}
