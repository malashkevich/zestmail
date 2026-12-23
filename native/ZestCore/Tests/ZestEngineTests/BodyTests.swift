import Foundation
import Testing
import ZestCore
import ZestMime
import ZestStore
@testable import ZestEngine

@Suite struct Bodies {
    static let html = "<p>Привет <b>бюджет</b></p>"

    static func data() -> FakeDataset {
        let date = Date(timeIntervalSince1970: 1_700_200_000)
        return dataset(extra: [
            FakeMessage(key: 60, from: ann, to: [owner], subject: "Files", text: "See секрет", html: html,
                        attachments: [FakeAttachment(filename: "Отчёт.pdf", mimeType: "application/pdf", data: Data("pdf!".utf8))],
                        date: date),
        ])
    }

    @Test(arguments: modes) func loadsOnceAndCaches(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: Self.data())
        try await h.engine.refresh()
        let id = try await h.row("Files").id
        #expect(try await h.store.match("секрет", in: h.account).fetch().map(\.id) == [id])
        #expect(try await h.store.match("бюджет", in: h.account).fetch().isEmpty)
        await h.backend.setDelay(.milliseconds(20))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<10 { group.addTask { try await h.engine.loadBody(id) } }
            try await group.waitForAll()
        }
        try await h.engine.loadBody(id)
        #expect(await h.backend.callCount(.fetchRaw) == 1)

        let detail = try #require(try await h.detail(id))
        let body = try #require(detail.body)
        #expect(detail.bodyState == .loaded && detail.row.hasAttachments)
        #expect(body.html?.contains("<b>бюджет</b>") == true && body.text?.contains("See секрет") == true)
        #expect(body.attachments.map(\.filename) == ["Отчёт.pdf"])
        #expect(try Data(contentsOf: body.attachments[0].fileURL) == Data("pdf!".utf8))
        #expect(try Data(contentsOf: body.rawURL) == (await h.backend.fetchRaw(h.remote("Files"))))
        let rendered = MessageRenderer.render(try #require(ParsedMessage(detail)))
        #expect(rendered.html.contains("бюджет"))

        // Deletion on the server removes the files too.
        try await h.backend.remoteDelete(h.remote("Files"))
        try await h.engine.refresh()
        try await h.engine.refresh()
        #expect(try await h.detail(id) == nil)
        #expect(!exists(body.rawURL) && !exists(body.attachments[0].fileURL))
    }

    @Test(arguments: modes) func bodyTextIsSearchable(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(extra: [
            FakeMessage(key: 61, from: ann, to: [owner], subject: "Long", text: String(repeating: "слово ", count: 60) + "жемчужина",
                        date: Date(timeIntervalSince1970: 1_700_200_000)),
        ]))
        try await h.engine.refresh()
        #expect(try await h.store.match("жемчужина", in: h.account).fetch().isEmpty)
        try await h.engine.loadBody(h.row("Long").id)
        #expect(try await h.store.match("ЖЕМЧУЖ", in: h.account).fetch().map(\.subject) == ["Long"])
    }

    @Test(arguments: modes) func cancellation(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        let id = try await h.row("Message 1").id
        await h.backend.setDelay(.milliseconds(300))
        let first = Task { try await h.engine.loadBody(id) }
        let second = Task { try await h.engine.loadBody(id) }
        try await eventually { await h.backend.callCount(.fetchRaw) == 1 }
        let clock = ContinuousClock.now
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(ContinuousClock.now - clock < .milliseconds(200))
        // The second one is still waiting, so the request goes on.
        try await second.value
        #expect(try await h.detail(id)?.bodyState == .loaded)

        // Nobody is waiting: the request is cancelled, and the message can be loaded again.
        let other = try await h.row("Message 2").id
        let alone = Task { try await h.engine.loadBody(other) }
        try await eventually { await h.backend.callCount(.fetchRaw) == 2 }
        alone.cancel()
        await #expect(throws: CancellationError.self) { try await alone.value }
        try await Task.sleep(for: .milliseconds(400))
        #expect(try await h.detail(other)?.bodyState == BodyState.none)
        await h.backend.setDelay(.zero)
        try await h.engine.loadBody(other)
        #expect(try await h.detail(other)?.bodyState == .loaded)
    }

    @Test(arguments: modes) func prefetchesNewestInbox(mode: ContainerKind) async throws {
        let h = try await Harness(mode, configure: { $0.prefetchCount = 3 })
        try await h.engine.start()
        try await eventually { await h.backend.callCount(.fetchRaw) == 3 }
        try await eventually {
            var states: [BodyState?] = []
            for row in try await h.list() { states.append(try await h.detail(row.id)?.bodyState) }
            return states == [.loaded, .loaded, .loaded, BodyState.none, BodyState.none, BodyState.none]
        }
        try await h.backend.deliver(subject: "New")
        try await eventually {
            guard let new = try await h.list().first(where: { $0.subject == "New" }) else { return false }
            return try await h.detail(new.id)?.bodyState == .loaded
        }
        #expect(await h.backend.callCount(.fetchRaw) == 4)
        await h.engine.stop()
    }

    /// A message opened by the user does not wait for the others to load.
    @Test(arguments: modes) func userLoadGoesBeforePrefetch(mode: ContainerKind) async throws {
        let h = try await Harness(mode, data: dataset(20), configure: { $0.prefetchCount = 19 })
        try await h.engine.refresh()
        let last = try await h.row("Message 1").id
        await h.backend.setDelay(.milliseconds(30))
        try await h.engine.start()
        try await eventually { await h.backend.callCount(.fetchRaw) >= 2 }
        try await h.engine.loadBody(last)
        #expect(await h.backend.callCount(.fetchRaw) < 8)
        await h.engine.stop()
    }

    @Test(arguments: modes) func followsMessageMovedElsewhere(mode: ContainerKind) async throws {
        let h = try await Harness(mode)
        try await h.engine.refresh()
        try await h.engine.open(h.mailbox(named: "Work").id)
        let id = try await h.row("Message 1").id
        try await h.backend.remoteMove(h.remote("Message 1"), to: #require(await h.backend.mailboxID(forPath: "Work")))
        try await h.engine.loadBody(id)
        #expect(try await h.detail(id)?.body?.text?.contains("Text 1") == true)

        let gone = try await h.row("Message 2").id
        try await h.backend.remoteDelete(h.remote("Message 2"))
        await #expect(throws: (any Error).self) { try await h.engine.loadBody(gone) }
    }
}
