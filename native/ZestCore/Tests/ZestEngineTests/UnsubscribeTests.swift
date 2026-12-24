import Foundation
import Synchronization
import Testing
import ZestCore
import ZestMime
@testable import ZestStore
@testable import ZestEngine

/// The requests that would have gone to senders' servers.
private final class Requests: Sendable {
    let urls = Mutex<[URL]>([])
    let failure: (any Error)?
    init(failure: (any Error)? = nil) { self.failure = failure }
    func send(_ url: URL) async throws {
        urls.withLock { $0.append(url) }
        if let failure { throw failure }
    }
    var all: [String] { urls.withLock { $0.map(\.absoluteString) } }
}

@Suite(.timeLimit(.minutes(1))) struct UnsubscribeTests {
    private let letter = EmailAddress(name: "Weekly", email: "News@weekly.example"), page = "https://weekly.example/u?id=1"

    private func newsletter(_ key: Int, _ subject: String, from: EmailAddress? = nil, read: Bool = true, in location: FakeLocation = .role(.inbox), _ lines: [String]) -> FakeMessage {
        FakeMessage(key: key, from: from ?? letter, to: [owner], subject: subject, text: subject, date: Date(timeIntervalSince1970: 1_700_100_000 + Double(key)),
                    isRead: read, location: location, headerLines: lines)
    }

    private func harness(_ mode: ContainerKind, _ messages: [FakeMessage], _ requests: Requests = Requests()) async throws -> Harness {
        let h = try await Harness(mode, data: dataset(extra: messages), configure: { $0.sendOneClick = { try await requests.send($0) } })
        try await h.engine.refresh()
        return h
    }

    private func loaded(_ h: Harness, _ subject: String) async throws -> MessageID {
        let id = try await h.row(subject).id
        try await h.engine.loadBody(id)
        return id
    }

    @Test(arguments: modes) func oneClick(mode: ContainerKind) async throws {
        let lines = FakeMessage.listHeader(id: "letter.weekly.example", links: ["mailto:leave@weekly.example", page], oneClick: true)
        let requests = Requests()
        let h = try await harness(mode, [newsletter(901, "One", lines), newsletter(902, "Two", lines)], requests)
        #expect(try await h.store.unsubscribe(of: h.row("One").id).fetch() == nil)
        let id = try await loaded(h, "One"), other = try await loaded(h, "Two")
        let found = try #require(try await h.store.unsubscribe(of: id).fetch())
        #expect(found.list == "letter.weekly.example" && found.unsubscribed == nil)
        #expect(found.offer.method == .oneClick(try #require(URL(string: page)), needsConfirmation: false))
        #expect(requests.all.isEmpty)

        #expect(try await h.engine.unsubscribe(from: id) == .request)
        #expect(requests.all == [page])
        #expect(await h.backend.acceptedMessages().isEmpty)
        // The whole list, not the one message.
        #expect(try await h.store.unsubscribe(of: other).fetch()?.unsubscribed?.way == .request)
        try await h.engine.markUnsubscribed(false, from: other)
        #expect(try await h.store.unsubscribe(of: id).fetch()?.unsubscribed == nil)
    }

    @Test(arguments: modes) func failureIsNotRemembered(mode: ContainerKind) async throws {
        let requests = Requests(failure: OneClickRequest.Failure.refused(status: 500))
        let h = try await harness(mode, [newsletter(901, "One", FakeMessage.listHeader(id: "letter.weekly.example", links: [page], oneClick: true))], requests)
        let id = try await loaded(h, "One")
        await #expect(throws: OneClickRequest.Failure.refused(status: 500)) { try await h.engine.unsubscribe(from: id) }
        #expect(try await h.store.unsubscribe(of: id).fetch()?.unsubscribed == nil)
    }

    @Test(arguments: modes) func byMail(mode: ContainerKind) async throws {
        let link = "mailto:leave@weekly.example?subject=leave%201&body=Please%0D%0Ago&cc=spy@weekly.example"
        let requests = Requests()
        let h = try await harness(mode, [newsletter(901, "One", FakeMessage.listHeader(id: "letter.weekly.example", links: [link]))], requests)
        let id = try await loaded(h, "One")
        #expect(try await h.store.unsubscribe(of: id).fetch()?.offer.method == .mail(try #require(URL(string: link))))
        try await h.engine.start()
        #expect(try await h.engine.unsubscribe(from: id) == .mail)
        try await eventually { await h.backend.acceptedMessages().count == 1 }
        let sent = try MimeParser.parse(try #require(await h.backend.acceptedMessages().first))
        #expect(sent.from.map(\.email) == [owner.email])
        #expect(sent.to.map(\.email) == ["leave@weekly.example"] && sent.cc.isEmpty)
        #expect(sent.subject == "leave 1")
        #expect(sent.text?.contains("Please") == true && sent.text?.contains("go") == true)
        #expect(requests.all.isEmpty)
        #expect(try await h.store.unsubscribe(of: id).fetch()?.unsubscribed?.way == .mail)
        await h.engine.stop()
    }

    /// Nothing is sent for a page; the user says when they are done.
    @Test(arguments: modes) func page(mode: ContainerKind) async throws {
        let requests = Requests()
        // One-click is offered, but the signature is broken: only the page is left.
        let h = try await harness(mode, [newsletter(901, "One", FakeMessage.listHeader(id: "letter.weekly.example", links: [page], oneClick: true, dkim: "fail")),
                                         newsletter(902, "Unsigned", FakeMessage.listHeader(id: "other.weekly.example", links: [page], oneClick: true, dkim: nil))], requests)
        let id = try await loaded(h, "One"), url = try #require(URL(string: page))
        #expect(try await h.store.unsubscribe(of: id).fetch()?.offer.method == .page(url))
        #expect(try await h.engine.unsubscribe(from: id) == nil)
        #expect(requests.all.isEmpty)
        #expect(await h.backend.acceptedMessages().isEmpty)
        try await h.engine.markUnsubscribed(from: id)
        #expect(try await h.store.unsubscribe(of: id).fetch()?.unsubscribed?.way == .page)
        #expect(try await h.store.unsubscribe(of: loaded(h, "Unsigned")).fetch()?.offer.method == .oneClick(url, needsConfirmation: true))
    }

    @Test(arguments: modes) func subscriptions(mode: ContainerKind) async throws {
        let lines = FakeMessage.listHeader(id: "letter.weekly.example", links: [page])
        let bare = ["List-Unsubscribe: <https://shop.example/u>"], shop = EmailAddress(name: "Shop", email: "Shop@shop.example")
        let h = try await harness(mode, [newsletter(901, "One", lines), newsletter(902, "Two", from: EmailAddress(name: "New name", email: "b@weekly.example"), read: false, lines),
                                         newsletter(903, "Sale", from: shop, bare), newsletter(904, "Thrown", in: .role(.trash), lines)])
        let trash = try await h.mailbox(.trash).id
        try await h.engine.open(trash)
        for subject in ["One", "Two", "Sale", "Message 1"] { _ = try await loaded(h, subject) }
        try await h.engine.loadBody(h.row("Thrown", in: .trash).id)
        let found = try await h.store.subscriptions(of: h.account).fetch()
        #expect(found.map(\.id) == ["letter.weekly.example", "shop@shop.example"])
        #expect(found.map(\.messageCount) == [2, 1] && found.map(\.unreadCount) == [1, 0])
        #expect(found.first?.sender.name == "New name")
        #expect(try await found.first?.latest == h.row("Two").id)
        #expect(found.allSatisfy { $0.unsubscribed == nil })
        try await h.engine.markUnsubscribed(from: try #require(found.last).latest)
        #expect(try await h.store.subscriptions(of: h.account).fetch().last?.unsubscribed != nil)
    }

    @Test(arguments: modes) func messagesLoadedBeforeTheUpgradeAreLookedThrough(mode: ContainerKind) async throws {
        let h = try await harness(mode, [newsletter(901, "One", FakeMessage.listHeader(id: "letter.weekly.example", links: [page]))])
        let id = try await loaded(h, "One")
        _ = try await loaded(h, "Message 1")
        try await h.store.write { db in try db.execute(sql: "UPDATE message SET has_unsubscribe = NULL; DELETE FROM unsubscribe_offer") }
        let engine = try await SyncEngine(store: h.store, account: h.account, backend: h.backend, configuration: {
            var configuration = Harness.configuration()
            configuration.prefetchCount = 1
            return configuration
        }())
        try await engine.start()
        try await eventually { try await h.store.unsubscribe(of: id).fetch() != nil }
        try await eventually { try await h.store.bodiesWithoutUnsubscribeCheck(account: h.account, limit: 10).isEmpty }
        await engine.stop()
    }

    @Test(arguments: modes) func foreignMessageIsRefused(mode: ContainerKind) async throws {
        let requests = Requests()
        let h = try await harness(mode, [newsletter(901, "One", FakeMessage.listHeader(id: "letter.weekly.example", links: [page], oneClick: true))], requests)
        let id = try await loaded(h, "One")
        let other = try await Harness(mode, store: h.store, email: "other@example.com", configure: { $0.sendOneClick = { try await requests.send($0) } })
        await #expect(throws: StoreError.messageNotFound) { try await other.engine.unsubscribe(from: id) }
        await #expect(throws: StoreError.messageNotFound) { try await other.engine.markUnsubscribed(from: id) }
        #expect(requests.all.isEmpty)
    }
}

// MARK: - The request itself

/// Answers instead of the network. The path says how.
private final class SenderServer: URLProtocol, @unchecked Sendable {
    static let seen = Mutex<[(url: URL, method: String?, headers: [String: String], body: String)]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 256)
            while case let count = stream.read(&buffer, maxLength: 256), count > 0 { body.append(contentsOf: buffer[..<count]) }
        }
        let entry = (url, request.httpMethod, request.allHTTPHeaderFields ?? [:], String(decoding: body, as: UTF8.self))
        Self.seen.withLock { $0.append(entry) }
        func respond(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        let target = ["/to-https": "https://list.example/done", "/to-http": "http://list.example/done"][url.path()].flatMap(URL.init(string:))
        if let target {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: respond(302, ["Location": target.absoluteString]))
            // The session decides whether to go on; if it does not, this is the answer.
            client?.urlProtocol(self, didReceive: respond(302), cacheStoragePolicy: .notAllowed)
        } else {
            client?.urlProtocol(self, didReceive: respond(url.path() == "/broken" ? 500 : 200, ["Set-Cookie": "id=1"]), cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    static func requests(host: String) -> [(url: URL, method: String?, headers: [String: String], body: String)] {
        seen.withLock { $0.filter { $0.url.host() == host } }
    }
}

@Suite struct OneClickRequestTests {
    private func send(_ url: String) async throws { try await OneClickRequest.send(to: URL(string: url)!, protocols: [SenderServer.self]) }

    @Test func request() async throws {
        try await send("https://ok.example/u?id=1")
        try await send("https://ok.example/u?id=2")
        let requests = SenderServer.requests(host: "ok.example")
        #expect(requests.map(\.method) == ["POST", "POST"])
        #expect(requests.map(\.body) == ["List-Unsubscribe=One-Click", "List-Unsubscribe=One-Click"])
        #expect(requests.allSatisfy { $0.headers["Content-Type"] == "application/x-www-form-urlencoded" && $0.headers["Cookie"] == nil && $0.headers["Authorization"] == nil })
    }

    @Test func failures() async throws {
        await #expect(throws: OneClickRequest.Failure.notSecure) { try await send("http://plain.example/u") }
        #expect(SenderServer.requests(host: "plain.example").isEmpty)
        await #expect(throws: OneClickRequest.Failure.refused(status: 500)) { try await send("https://broken.example/broken") }
    }

    /// The guard lets a redirect through only to HTTPS.
    @Test func redirects() async throws {
        await #expect(throws: OneClickRequest.Failure.redirected) { try await send("https://down.example/to-http") }
        #expect(SenderServer.requests(host: "list.example").allSatisfy { $0.url.scheme == "https" })
    }
}
