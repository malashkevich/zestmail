import Foundation
import Synchronization
import Testing
import ZestCore
import ZestMime
@testable import ZestStore
@testable import ZestEngine

@Suite(.timeLimit(.minutes(1))) struct SubscriptionTests {
    private let page = "https://weekly.example/u?id=1"
    private var signed: [String] { FakeMessage.listHeader(id: "letter.weekly.example", links: [page], oneClick: true) }

    private func letters(_ count: Int, _ lines: [String], from key: Int = 900, name: String = "Letter", in location: FakeLocation = .role(.inbox)) -> [FakeMessage] {
        (1...count).map { index in
            FakeMessage(key: key + index, from: EmailAddress(name: "Weekly", email: "news@weekly.example"), to: [owner], subject: "\(name) \(index)", text: "Hi",
                        date: Date(timeIntervalSince1970: 1_700_100_000 + Double(index)), isRead: false, location: location, headerLines: lines)
        }
    }

    private func harness(_ mode: ContainerKind, _ messages: [FakeMessage], sending: @escaping @Sendable (URL) async throws -> Void = { _ in }) async throws -> Harness {
        let h = try await Harness(mode, data: dataset(extra: messages), configure: {
            $0.sendOneClick = sending
            $0.listHeaderPause = .zero
        })
        return h
    }

    private func only(_ h: Harness) async throws -> MailSubscription {
        let found = try await h.store.subscriptions(of: h.account).fetch()
        #expect(found.count == 1)
        return try #require(found.first)
    }

    /// Both ways of reading a List-Id must agree, or a list would fall apart into two.
    @Test(arguments: ["<a.example>", "\"Name, (x) <b>\" <A.Example>", "Name (comment <c>) <a.example>", "a.example", "=?utf-8?q?N?= <a. example>", ""])
    func theListIsTheSameInBothReadings(value: String) {
        let headers = MessageHeaders(fields: [.init(name: "List-Id", value: value), .init(name: "List-Unsubscribe", value: "<https://a.example/u>")])
        #expect(ListHeaders(headers).listID == ListUnsubscribe(headers)?.listID)
    }

    @Test(arguments: modes) func listsAreKnownWithoutBodies(mode: ContainerKind) async throws {
        let h = try await harness(mode, letters(3, signed) + letters(1, ["Precedence: bulk"], from: 950, name: "Notice"))
        try await h.engine.refresh()
        let found = try await h.store.subscriptions(of: h.account).fetch()
        #expect(found.map(\.id) == ["letter.weekly.example", "news@weekly.example"])
        #expect(found.map(\.messageCount) == [3, 1] && found.map { $0.latestOffering != nil } == [true, false])
        let raw = await h.backend.callCount(.fetchRaw), asked = await h.backend.callCount(.fetchListHeaders)
        #expect(raw == 0 && asked == 0)
        #expect(try await h.store.listCoverage(of: h.account).fetch().isComplete)
    }

    @Test(arguments: modes) func oldMailIsLookedThroughInTheBackground(mode: ContainerKind) async throws {
        let h = try await harness(mode, letters(30, signed))
        await h.backend.setHeadersHaveLists(false)
        try await h.engine.refresh()
        #expect(try await h.store.subscriptions(of: h.account).fetch().isEmpty)
        #expect(try await h.store.listCoverage(of: h.account).fetch().examined == 0)
        // This one is on the Mac: the server is not asked about it.
        try await h.store.write { try $0.execute(sql: "UPDATE message SET list_examined = 0") }
        try await h.engine.start()
        try await eventually { try await h.store.listCoverage(of: h.account).fetch().isComplete }
        #expect(try await only(h).messageCount == 30)
        #expect(await h.backend.callCount(.fetchListHeaders) == 2, "36 messages in Inbox, 25 at a time")
        await h.engine.stop()
    }

    @Test(arguments: modes) func aDownloadedMessageIsReadFromItsFile(mode: ContainerKind) async throws {
        let h = try await harness(mode, letters(1, signed))
        await h.backend.setHeadersHaveLists(false)
        try await h.engine.refresh()
        try await h.engine.loadBody(h.row("Letter 1").id)
        #expect(try await only(h).offer?.method == .oneClick(try #require(URL(string: page)), needsConfirmation: false))
        try await h.store.write { try $0.execute(sql: "UPDATE message SET list_examined = 0; DELETE FROM list_message") }
        await h.backend.setPersistentFailure(.offline, for: [.fetchListHeaders])
        try await h.engine.start()
        try await eventually { try await h.store.subscriptions(of: h.account).fetch().count == 1 }
        await h.engine.stop()
    }

    @Test(arguments: modes) func theCheckGoesOnAfterAFailure(mode: ContainerKind) async throws {
        let h = try await harness(mode, letters(2, signed))
        await h.backend.setHeadersHaveLists(false)
        await h.backend.injectFailure(.offline, for: .fetchListHeaders)
        try await h.engine.start()
        try await eventually { await h.backend.callCount(.fetchListHeaders) == 1 }
        try await eventually {
            try await h.engine.refresh()
            return try await h.store.listCoverage(of: h.account).fetch().isComplete
        }
        #expect(try await only(h).messageCount == 2)
        await h.engine.stop()
    }

    @Test(arguments: modes) func theOfferTakesTheWholeMessage(mode: ContainerKind) async throws {
        let h = try await harness(mode, letters(2, signed))
        try await h.engine.refresh()
        let list = try await only(h), latest = try #require(list.latestOffering)
        #expect(list.offer == nil)
        #expect(try await h.engine.unsubscribeOffer(of: latest)?.method == .oneClick(try #require(URL(string: page)), needsConfirmation: false))
        #expect(try await only(h).offer != nil)
        let other = try await Harness(mode, store: h.store, email: "other@example.com")
        await #expect(throws: StoreError.messageNotFound) { try await other.engine.unsubscribeOffer(of: latest) }
    }

    @Test(arguments: modes) func aFailureIsRememberedUntilItWorks(mode: ContainerKind) async throws {
        let refuses = Mutex(true)
        let h = try await harness(mode, letters(1, signed)) { _ in
            if refuses.withLock({ $0 }) { throw OneClickRequest.Failure.refused(status: 500) }
        }
        try await h.engine.refresh()
        let id = try #require(try await only(h).latestOffering)
        _ = try await h.engine.unsubscribeOffer(of: id)
        await #expect(throws: OneClickRequest.Failure.refused(status: 500)) { try await h.engine.unsubscribe(from: id) }
        let failed = try await only(h)
        #expect(failed.failure?.message.contains("500") == true && failed.unsubscribed == nil)
        refuses.withLock { $0 = false }
        #expect(try await h.engine.unsubscribe(from: id) == .request)
        let done = try await only(h)
        #expect(done.failure == nil && done.unsubscribed?.way == .request && done.countSinceUnsubscribed == 0)
        try await h.backend.deliver(from: EmailAddress(email: "news@weekly.example"), subject: "Again", date: Date().addingTimeInterval(60), headerLines: signed)
        try await h.engine.refresh()
        #expect(try await only(h).countSinceUnsubscribed == 1)
    }

    /// "Unsubscribe and Delete All", and undo: the messages come back, the list stays left.
    @Test(arguments: modes) func unsubscribeDeleteAndUndo(mode: ContainerKind) async throws {
        let h = try await harness(mode, letters(3, signed) + letters(1, signed, from: 950, name: "Kept", in: .role(.archive)))
        try await h.engine.start()
        try await eventually { h.engine.status.lastSyncedAt != nil }
        try await h.engine.open(h.archive().id)
        let list = try await only(h), id = try #require(list.latestOffering)
        #expect(list.messageCount == 4 && list.inboxCount == 3)
        _ = try await h.engine.unsubscribeOffer(of: id)
        try await h.engine.unsubscribe(from: id)
        // Offline: the action waits, the screen shows it at once.
        await h.backend.setPersistentFailure(.offline)
        let undo = try await h.engine.perform(.trash(h.store.messages(ofList: list.id, account: h.account).fetch()))
        #expect(try await h.store.subscriptions(of: h.account).fetch().isEmpty)
        let shown = try await h.subjects()
        #expect(shown.allSatisfy { !$0.hasPrefix("Letter") })
        await h.backend.clearFailures()
        try await eventually {
            let letter = try await h.isOnServer("Letter 1", in: .trash), kept = try await h.isOnServer("Kept 1", in: .trash)
            return letter && kept
        }

        try await h.engine.undo(undo)
        try await eventually { try await h.isOnServer("Letter 1", in: .inbox) }
        let back = try await only(h)
        #expect(back.messageCount == 4 && back.inboxCount == 3 && back.unsubscribed != nil)
        let isInInbox = try await h.isOnServer("Kept 1", in: .inbox)
        #expect(!isInInbox)
        await h.engine.stop()
    }
}
