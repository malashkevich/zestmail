import ZestCore
import Foundation
import Synchronization
import Testing
@testable import ZestGmail

/// A history record in the documented shape: `messages` duplicates the content of the other fields.
private func record(_ id: Int, added: [String] = [], deleted: [String] = [],
                    labelsAdded: [String] = [], labelsRemoved: [String] = []) -> String {
    func refs(_ ids: [String], labels: String = "") -> String {
        ids.map { #"{"message":{"id":"\#($0)","threadId":"t-\#($0)","labelIds":["INBOX"]}\#(labels)}"# }.joined(separator: ",")
    }
    var fields = [#""id":"\#(id)""#]
    let all = (added + deleted + labelsAdded + labelsRemoved).map { #"{"id":"\#($0)","threadId":"t-\#($0)"}"# }
    fields.append(#""messages":[\#(all.joined(separator: ","))]"#)
    if !added.isEmpty { fields.append(#""messagesAdded":[\#(refs(added))]"#) }
    if !deleted.isEmpty { fields.append(#""messagesDeleted":[\#(refs(deleted))]"#) }
    if !labelsAdded.isEmpty { fields.append(#""labelsAdded":[\#(refs(labelsAdded, labels: #","labelIds":["STARRED"]"#))]"#) }
    if !labelsRemoved.isEmpty { fields.append(#""labelsRemoved":[\#(refs(labelsRemoved, labels: #","labelIds":["UNREAD"]"#))]"#) }
    return "{\(fields.joined(separator: ","))}"
}

private func history(_ records: [String], next: String? = nil, current: Int) -> StubTransport.Reply {
    var fields = [#""historyId":"\#(current)""#]
    if !records.isEmpty { fields.append(#""history":[\#(records.joined(separator: ","))]"#) }
    if let next { fields.append(#""nextPageToken":"\#(next)""#) }
    return .json("{\(fields.joined(separator: ","))}")
}

private func profile(_ id: Int) -> StubTransport.Reply {
    .json(#"{"emailAddress":"owner@example.com","messagesTotal":10,"threadsTotal":5,"historyId":"\#(id)"}"#)
}

private func messageID(_ request: URLRequest) -> String { String(request.path.split(separator: "/").last!) }

private extension StubTransport {
    var historyCalls: [URLRequest] { requests.filter { $0.path.hasSuffix("/history") } }
    var fetched: [String] { requests.filter { $0.path.contains("/messages/") }.map(messageID).sorted() }
}

@Suite struct CursorTests {
    @Test func roundTrip() {
        for id in [UInt64(0), 987_654, .max] { #expect(GmailCursor.decode(GmailCursor.encode(id)) == id) }
        #expect(String(decoding: GmailCursor.encode(42).rawValue, as: UTF8.self) == "gmail-history:1:42")
    }

    @Test func malformed() {
        for text in ["", "42", "gmail-history:1:", "gmail-history:1:abc", "gmail-history:1:-5", "gmail-history:2:42"] {
            #expect(GmailCursor.decode(SyncCursor(rawValue: Data(text.utf8))) == nil)
        }
        #expect(GmailCursor.decode(SyncCursor(rawValue: Data([0xFF, 0xFE]))) == nil)
    }
}

@Suite struct ChangesTests {
    @Test func nilCursorReturnsNow() async throws {
        let (backend, transport) = try makeBackend { _ in profile(5000) }
        let batch = try await backend.changes(in: .account, since: nil, limit: 100)
        #expect(batch.upserts.isEmpty && batch.removals.isEmpty && !batch.hasMore && !batch.resetRequired)
        #expect(batch.nextCursor == GmailCursor.encode(5000))
        #expect(transport.requests.map(\.call) == ["GET profile"])
    }

    @Test func pagesCoalesceAndReturnCurrentState() async throws {
        let (backend, transport) = try makeBackend { request in
            if request.path.hasSuffix("/history") {
                if request.query("pageToken").isEmpty {
                    return history([record(101, added: ["a"]), record(103, labelsAdded: ["a", "b"])], next: "p/2", current: 200)
                }
                // The mailbox moved ahead while we were paging: the cursor is still from the first page
                return history([record(150, labelsRemoved: ["a"]), record(151, added: ["c"])], current: 260)
            }
            let id = messageID(request)
            return .json(Fixture.shortMessage(id: id, labels: id == "b" ? ["TRASH", "Label_1"] : ["INBOX", "UNREAD", "IMPORTANT"]))
        }
        let batch = try await backend.changes(in: .account, since: GmailCursor.encode(100), limit: 100)

        #expect(batch.upserts.map(\.id) == ids("a", "b", "c"))
        #expect(batch.removals.isEmpty && !batch.hasMore && !batch.resetRequired)
        #expect(batch.nextCursor == GmailCursor.encode(200))
        #expect(batch.upserts[0].mailboxes.map(\.rawValue) == ["INBOX", "ZEST_ALL_MAIL"])
        #expect(!batch.upserts[0].isRead)
        #expect(batch.upserts[1].mailboxes.map(\.rawValue) == ["TRASH"]) // in Trash, only Trash

        let calls = transport.historyCalls
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.query("startHistoryId") == ["100"] })
        #expect(calls[0].query("historyTypes") == ["messageAdded", "messageDeleted", "labelAdded", "labelRemoved"])
        #expect(calls[1].query("pageToken") == ["p/2"])
        #expect(transport.fetched == ["a", "b", "c"]) // "a": one request for three records
        let get = try #require(transport.requests.first { $0.path.hasSuffix("/messages/a") })
        #expect(get.query("format") == ["metadata"])
    }

    @Test func deletedAndMissingBecomeRemovals() async throws {
        let (backend, transport) = try makeBackend { request in
            if request.path.hasSuffix("/history") {
                return history([record(11, added: ["kept", "gone", "vanished"]), record(12, deleted: ["gone", "old"])], current: 12)
            }
            return messageID(request) == "vanished" ? notFoundReply : .json(Fixture.shortMessage(id: messageID(request)))
        }
        let batch = try await backend.changes(in: .account, since: GmailCursor.encode(10), limit: 100)
        #expect(batch.upserts.map(\.id) == ids("kept"))
        #expect(Set(batch.removals) == Set(ids("gone", "old", "vanished")))
        #expect(batch.removals.count == 3)
        #expect(transport.fetched == ["kept", "vanished"]) // deleted ones are not requested
    }

    /// A real server in miniature: records strictly after startHistoryId, two per page.
    @Test(arguments: [1, 2, 3, 4, 5, 100]) func continuationLosesNothing(limit: Int) async throws {
        let log: [(id: Int, message: String)] = [(101, "a"), (105, "b"), (106, "a"), (110, "c"), (120, "d"), (121, "e"), (130, "f")]
        let (backend, _) = try makeBackend { request in
            guard request.path.hasSuffix("/history") else { return .json(Fixture.shortMessage(id: messageID(request))) }
            let start = Int(request.query("startHistoryId")[0])!
            let offset = Int(request.query("pageToken").first ?? "0")!
            let rest = log.filter { $0.id > start }
            let slice = rest.dropFirst(offset).prefix(2)
            return history(slice.map { record($0.id, added: [$0.message]) },
                           next: offset + 2 < rest.count ? String(offset + 2) : nil, current: 140)
        }
        var cursor = GmailCursor.encode(100)
        var seen: [String] = []
        var calls = 0
        while true {
            let batch = try await backend.changes(in: .account, since: cursor, limit: limit)
            #expect(batch.upserts.count <= limit)
            seen += batch.upserts.map(\.id.rawValue)
            cursor = batch.nextCursor
            calls += 1
            if !batch.hasMore { break }
            try #require(calls < 20)
        }
        #expect(Set(seen) == ["a", "b", "c", "d", "e", "f"])
        #expect(cursor == GmailCursor.encode(140))
        let empty = try await backend.changes(in: .account, since: cursor, limit: limit)
        #expect(empty.upserts.isEmpty && !empty.hasMore && empty.nextCursor == cursor)
    }

    @Test func stopsAtLastProcessedRecord() async throws {
        let (backend, transport) = try makeBackend { request in
            request.path.hasSuffix("/history")
                ? history([record(11, added: ["a"]), record(12, labelsAdded: ["a"]), record(13, added: ["b", "c"])], current: 99)
                : .json(Fixture.shortMessage(id: messageID(request)))
        }
        let batch = try await backend.changes(in: .account, since: GmailCursor.encode(10), limit: 2)
        #expect(batch.upserts.map(\.id) == ids("a"))
        #expect(batch.hasMore)
        #expect(batch.nextCursor == GmailCursor.encode(12))
        #expect(transport.fetched == ["a"])
    }

    @Test func oversizedFirstRecordStillAdvances() async throws {
        let (backend, _) = try makeBackend { request in
            request.path.hasSuffix("/history")
                ? history([record(11, labelsAdded: ["a", "b", "c"]), record(12, added: ["d"])], current: 12)
                : .json(Fixture.shortMessage(id: messageID(request)))
        }
        let batch = try await backend.changes(in: .account, since: GmailCursor.encode(10), limit: 1)
        #expect(batch.upserts.count == 3)
        #expect(batch.hasMore && batch.nextCursor == GmailCursor.encode(11))
    }

    @Test func expiredOrMalformedCursorRequiresReset() async throws {
        let (backend, transport) = try makeBackend { _ in notFoundReply }
        #expect(try await backend.changes(in: .account, since: GmailCursor.encode(1), limit: 10).resetRequired)
        #expect(transport.requests.count == 1)
        let garbage = SyncCursor(rawValue: Data("garbage".utf8))
        #expect(try await backend.changes(in: .account, since: garbage, limit: 10).resetRequired)
        #expect(transport.requests.count == 1) // without a network
    }

    @Test func mailboxScopeIsRejected() async throws {
        let (backend, transport) = try makeBackend { _ in .init() }
        await #expect {
            _ = try await backend.changes(in: .mailbox(RemoteMailboxID("INBOX")), since: nil, limit: 10)
        } throws: { if case BackendError.server(400, _) = $0 { true } else { false } }
        #expect(transport.requests.isEmpty)
    }

    @Test func errorsAreMapped() async throws {
        let (offline, _) = try makeBackend { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: BackendError.offline) {
            _ = try await offline.changes(in: .account, since: GmailCursor.encode(1), limit: 10)
        }
        // A header error (not 404) does not turn into a removal and does not move the cursor
        let (broken, _) = try makeBackend { request in
            request.path.hasSuffix("/history") ? history([record(2, added: ["a"])], current: 2)
                : .json(#"{"error":{"code":400,"message":"Bad"}}"#, status: 400)
        }
        await #expect(throws: BackendError.server(status: 400, message: "Bad")) {
            _ = try await broken.changes(in: .account, since: GmailCursor.encode(1), limit: 10)
        }
    }
}

// MARK: - Polling

/// A clock that moves only at the test's command.
private final class ManualSleeper: Sendable {
    private struct State { var waiting: CheckedContinuation<Void, any Error>?; var delays: [TimeInterval] = []; var cancelled = false }
    private let state = Mutex(State())

    var delays: [TimeInterval] { state.withLock { $0.delays } }
    var wasCancelled: Bool { state.withLock { $0.cancelled } }

    func sleep(_ seconds: TimeInterval) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = state.withLock { state in
                    if !state.cancelled { state.waiting = continuation; state.delays.append(seconds) }
                    return state.cancelled
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiting = state.withLock { state in
                state.cancelled = true
                defer { state.waiting = nil }
                return state.waiting
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    /// Waits until polling goes to sleep for the n-th time.
    func asleep(_ count: Int) async throws {
        try await until { self.state.withLock { $0.delays.count >= count && $0.waiting != nil } }
    }

    func wake() {
        let waiting = state.withLock { state in
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume()
    }
}

private func until(_ condition: @Sendable () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        try #require(ContinuousClock.now < deadline, "condition not met in time")
        try await Task.sleep(for: .milliseconds(2))
    }
}

@Suite struct EventsTests {
    private func start(lastSynced: UInt64? = nil, _ replies: @escaping @Sendable (Int) throws -> StubTransport.Reply)
        throws -> (sleeper: ManualSleeper, transport: StubTransport, events: Recorder<BackendEvent>, reader: Task<Void, Never>) {
        let sleeper = ManualSleeper()
        let count = Mutex(0)
        let transport = StubTransport { _ in try replies(count.withLock { $0 += 1; return $0 }) }
        let store = InMemoryTokenStore(validTokens())
        let provider = TokenProvider(client: OAuthClient(config: testConfig, transport: transport), store: store,
                                     email: ownerEmail, initial: try store.load())
        let backend = GmailBackend(tokens: provider, transport: transport, pollInterval: 20) { try await sleeper.sleep($0) }
        backend.state.withLock { $0.lastSyncedHistoryID = lastSynced }
        let events = Recorder<BackendEvent>()
        let stream = backend.events()
        let reader = Task { for await event in stream { events.append(event) } }
        return (sleeper, transport, events, reader)
    }

    @Test func yieldsOnlyWhenHistoryAdvances() async throws {
        let ids = [100, 100, 105, 105, 104, 105, 106]
        let run = try start { profile(ids[min($0, ids.count) - 1]) }
        let expected = [0, 0, 1, 1, 1, 1, 2]
        for (index, count) in expected.enumerated() {
            try await run.sleeper.asleep(index + 1)
            try await until { run.events.count >= count }
            #expect(run.events.count == count)
            run.sleeper.wake()
        }
        #expect(run.events.all.allSatisfy { $0 == .changed(.account) })
        #expect(run.transport.requests.allSatisfy { $0.call == "GET profile" })
        #expect(run.sleeper.delays.allSatisfy { $0 == 20 })
        run.reader.cancel()
    }

    @Test func countsFromLastCursor() async throws {
        let run = try start(lastSynced: 90) { _ in profile(100) }
        try await until { run.events.count == 1 }
        run.reader.cancel()
    }

    @Test func stopsOnCancel() async throws {
        let run = try start { _ in profile(1) }
        try await run.sleeper.asleep(1)
        run.reader.cancel()
        await run.reader.value
        try await until { run.sleeper.wasCancelled }
        try await Task.sleep(for: .milliseconds(20))
        #expect(run.transport.requests.count == 1)
    }

    @Test func backsOffOnErrorsAndRecovers() async throws {
        let run = try start { call in
            switch call {
            case 1, 7: return profile(1)
            case 2...5: throw URLError(.notConnectedToInternet)
            case 6: return .json(#"{"error":{"code":429,"message":"slow"}}"#, status: 429, headers: ["Retry-After": "300"])
            default: return profile(2)
            }
        }
        for step in 1...7 {
            try await run.sleeper.asleep(step)
            run.sleeper.wake()
        }
        try await run.sleeper.asleep(8)
        #expect(run.sleeper.delays == [20, 40, 80, 120, 120, 300, 20, 20])
        try await until { run.events.count == 1 }
        #expect(run.transport.requests.count == 8) // without internal retries
        run.reader.cancel()
    }
}

@Suite struct QuotaTests {
    @Test func backgroundLeavesRoomForUser() {
        let clock = Mutex(TimeInterval(0))
        let quota = QuotaLimiter { clock.withLock { $0 } }
        for _ in 0..<250 { #expect(quota.reserve(cost: 20, interactive: false) == 0) }
        #expect(quota.reserve(cost: 20, interactive: false) == 60) // the 251st header waits for the end of the window
        #expect(quota.reserve(cost: 60, interactive: true) == 0)
        clock.withLock { $0 = 60 }
        #expect(quota.reserve(cost: 20, interactive: false) == 0)
    }

    @Test func bodiesInAdvanceLeaveRoomForNewMail() {
        let quota = QuotaLimiter { 0 }
        for _ in 0..<50 { #expect(quota.reserve(cost: 60, interactive: false, isAhead: true) == 0) }
        #expect(quota.reserve(cost: 60, interactive: false, isAhead: true) == 60)
        // The headers of a page, and a body next to the open message.
        for _ in 0..<50 { #expect(quota.reserve(cost: 20, interactive: false) == 0) }
        #expect(quota.reserve(cost: 60, interactive: false) == 0)
        #expect(quota.reserve(cost: 60, interactive: true) == 0)
    }

    @Test func onlyBodiesInAdvanceTakeTheSmallShare() async throws {
        let sleeps = Recorder<TimeInterval>()
        let (backend, _) = try makeBackend(sleeps: sleeps) { _ in .json(#"{"id":"a","threadId":"t","raw":"YWI"}"#) }
        let id = RemoteMessageID("a")
        for _ in 0..<50 { _ = try await backend.fetchRaw(id, urgency: .ahead) }
        #expect(sleeps.count == 0)
        _ = try await backend.fetchRaw(id, urgency: .ahead)
        #expect(sleeps.count == 1)
        #expect(try await backend.fetchRaw(id, urgency: .nearby) == Data("ab".utf8))
        _ = try await backend.fetchRaw(id)
        #expect(sleeps.count == 1)
    }
}
