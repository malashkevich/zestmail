import Foundation
import Synchronization
import Testing
import ZestAuth
import ZestCore
@testable import ZestHubspot

struct ServiceTests {
    private let dataset = FakeDataset.sample()
    private let priya = EmailAddress(name: "Priya Raman", email: "priya@northwind.example")
    private var me: EmailAddress { dataset.owner }

    private func make(connected: Bool = true) -> (FakeHubspot, HubspotService, InMemoryLoggedEmails) {
        let hubspot = FakeHubspot.demo(dataset, delay: .zero), logged = InMemoryLoggedEmails()
        return (hubspot, hubspot.service(mailbox: me.email, logged: logged, connected: connected), logged)
    }

    private func service(_ transport: any HTTPTransport, _ store: InMemoryHubspotStore, _ authorizer: HubspotAuthorizer = .init { _ in ("code", "http://localhost") }) -> HubspotService {
        HubspotService(config: .init(clientID: "id", clientSecret: "secret"), mailbox: "me@x.example", store: store, logged: InMemoryLoggedEmails(),
                       transport: transport, authorizer: authorizer, now: { start }, sleep: { _ in })
    }

    private var message: LoggableMessage {
        LoggableMessage(messageID: "new@northwind.example", subject: "Something new", text: "Hi", date: start, sent: false, from: priya, to: [me])
    }

    @Test func isLoggedAsksOnce() async throws {
        let (hubspot, service, _) = make()
        let sam = try #require(dataset.messages.filter { $0.from.email == "sam@contoso.example" && $0.location == .role(.inbox) }.max { $0.date < $1.date })
        let logged = LoggableMessage(messageID: "sam@x", subject: sam.subject, date: sam.date, sent: false, from: sam.from, to: [me])
        #expect(try await service.isLogged(logged))
        #expect(try await !service.isLogged(message))
        let asked = hubspot.requests.count
        #expect(try await service.isLogged(logged))
        #expect(try await !service.isLogged(message))
        #expect(hubspot.requests.count == asked && hubspot.writes.isEmpty)
    }

    // MARK: Connection

    @Test func connectsAndDisconnects() async throws {
        let (_, service, _) = make(connected: false)
        #expect(await service.status() == HubspotStatus())
        await #expect(throws: HubspotError.notConnected) { try await service.person("priya@northwind.example") }
        let status = try await service.connect()
        #expect(status.isReady && status.portalID == FakeHubspot.portal && status.hubDomain == "demo.hubspot.example")
        #expect(try await service.person("Priya@Northwind.example").contact?.name == "Priya Raman")
        try await service.disconnect()
        #expect(await service.status() == HubspotStatus())
        await #expect(throws: HubspotError.notConnected) { try await service.person("priya@northwind.example") }
    }

    @Test func exchangesTheCode() async throws {
        let script = Script([(200, #"{"access_token":"a","refresh_token":"r","expires_in":1800}"#, [:]),
                             (200, #"{"active":true,"hub_id":7,"user":"u@x.example","hub_domain":"x.hubspot.com","scopes":["oauth"]}"#, [:])])
        let store = InMemoryHubspotStore()
        let status = try await service(script, store).connect()
        // Fewer scopes than the app asks for: connected, but has to be connected again.
        #expect(status == HubspotStatus(isConnected: true, needsReconnect: true, portalID: 7, hubDomain: "x.hubspot.com", user: "u@x.example"))
        let forms = script.requests.map { String(decoding: $0.httpBody ?? Data(), as: UTF8.self) }
        #expect(forms[0] == "client_id=id&client_secret=secret&grant_type=authorization_code&code=code&redirect_uri=http%3A%2F%2Flocalhost")
        #expect(forms[1] == "client_id=id&client_secret=secret&token_type_hint=access_token&token=a")
        #expect(script.requests.map { $0.url?.absoluteString } == ["https://api.hubspot.com/oauth/v3/token", "https://api.hubspot.com/oauth/v3/token/introspect"])
        #expect(try store.load()?.refreshToken == "r")
    }

    @Test func refusedCodeLeavesNothing() async throws {
        let store = InMemoryHubspotStore()
        await #expect(throws: HubspotError.refused("code expired")) {
            try await service(Script([(400, #"{"message":"code expired"}"#, [:])]), store).connect()
        }
        #expect(try store.load() == nil)
    }

    /// The browser part: the real listener on a free port, a fake browser.
    @Test func browserRoundTrip() async throws {
        let stale = Mutex<Int?>(nil)
        let authorizer = HubspotAuthorizer.browser(redirect: .init(port: 0, path: "/api/hubspot/callback"), timeout: .seconds(10)) { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            func value(_ name: String) -> String { items.first { $0.name == name }!.value! }
            _ = Task {
                let back = value("redirect_uri").replacingOccurrences(of: "localhost", with: "127.0.0.1")
                let (_, wrong) = try await URLSession.shared.data(from: URL(string: "\(back)?code=evil&state=wrong")!)
                stale.withLock { $0 = (wrong as? HTTPURLResponse)?.statusCode }
                _ = try await URLSession.shared.data(from: URL(string: "\(back)?code=good&state=\(value("state"))")!)
            }
        }
        let (code, redirect) = try await authorizer.authorize(.init(clientID: "id", clientSecret: "s"))
        #expect(code == "good" && redirect.hasSuffix("/api/hubspot/callback") && redirect.hasPrefix("http://localhost:"))
        #expect(stale.withLock { $0 } == 400)
    }

    @Test func refusalInTheBrowser() async throws {
        func authorizer(_ query: String) -> HubspotAuthorizer {
            .browser(redirect: .init(port: 0, path: "/cb"), timeout: .seconds(10)) { url in
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                let back = items.first { $0.name == "redirect_uri" }!.value!.replacingOccurrences(of: "localhost", with: "127.0.0.1")
                let state = items.first { $0.name == "state" }!.value!
                _ = Task { _ = try await URLSession.shared.data(from: URL(string: "\(back)?\(query)&state=\(state)")!) }
            }
        }
        await #expect(throws: CancellationError.self) { try await authorizer("error=access_denied").authorize(.init(clientID: "", clientSecret: "")) }
        await #expect(throws: HubspotError.refused("Scopes are wrong")) {
            try await authorizer("error=invalid_scope&error_description=Scopes%20are%20wrong").authorize(.init(clientID: "", clientSecret: ""))
        }
    }

    @Test func requestsShareOneRenewal() async throws {
        let transport = Gate { request in
            if request.url!.host() == "api.hubspot.com" {
                try await Task.sleep(for: .milliseconds(30))
                return (200, #"{"access_token":"new","expires_in":1800}"#)
            }
            return (200, #"{"results":[]}"#)
        }
        let store = InMemoryHubspotStore(connection(expiresIn: 10))
        let service = service(transport, store)
        async let a = service.person("a@y.example")
        async let b = service.person("b@y.example")
        _ = try await (a, b)
        #expect(transport.requests.count { $0.url!.host() == "api.hubspot.com" } == 1)
        #expect(transport.requests.filter { $0.url!.host() == "api.hubapi.com" }.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer new" })
        #expect(try store.load()?.accessToken == "new" && store.load()?.refreshToken == "refresh")
    }

    @Test func revokedConnectionAsksToReconnect() async throws {
        let store = InMemoryHubspotStore(connection(expiresIn: 10))
        let service = service(Script([(400, #"{"status":"BAD_REFRESH_TOKEN"}"#, [:])]), store)
        await #expect(throws: HubspotError.needsReconnect) { try await service.person("a@y.example") }
        #expect(await service.status().needsReconnect)
        #expect(try store.load()?.needsReconnect == true)
    }

    @Test func outageKeepsTheConnection() async throws {
        let store = InMemoryHubspotStore(connection(expiresIn: 10))
        let service = service(Script([(503, "", [:])]), store)
        await #expect(throws: HubspotError.api(status: 503, message: "HubSpot answered 503")) { try await service.person("a@y.example") }
        #expect(await service.status().isReady)
    }

    @Test func lateRenewalDoesNotReconnect() async throws {
        let transport = Gate { _ in
            try await Task.sleep(for: .milliseconds(80))
            return (200, #"{"access_token":"new","expires_in":1800}"#)
        }
        let store = InMemoryHubspotStore(connection(expiresIn: 10))
        let service = service(transport, store)
        let request = Task { try await service.person("a@y.example") }
        while transport.requests.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        try await service.disconnect()
        await #expect(throws: HubspotError.notConnected) { try await request.value }
        #expect(try store.load() == nil)
        #expect(await service.status() == HubspotStatus())
    }

    // MARK: People

    @Test func personForThePanel() async throws {
        let (hubspot, service, _) = make()
        let person = try await service.person(priya.email)
        #expect(person.contact?.owner == "Grace Hopper" && person.contact?.lifecycleStage == "Customer")
        #expect(person.companies.map(\.name) == ["ZestMail", "Northwind Traders"])
        #expect(person.deals.map(\.stage) == ["Contract sent", "Closed won"] && person.deals.map(\.closed) == [false, true])
        let count = hubspot.requests.count
        _ = try await service.person(priya.email)
        #expect(hubspot.requests.count == count)
        _ = try await service.person(priya.email, fresh: true)
        #expect(hubspot.requests.count > count)
        #expect(hubspot.writes.isEmpty)
    }

    @Test func createsAContactOnce() async throws {
        let (hubspot, service, _) = make()
        #expect(try await service.person("zoe@atelier.example").contact == nil)
        #expect(try await service.createContact("zoe@atelier.example", name: "Zoë Brontë").contact?.name == "Zoë Brontë")
        #expect(try await service.createContact("zoe@atelier.example", name: "Zoë Brontë").contact != nil)
        #expect(hubspot.writes == [.createContact(email: "zoe@atelier.example")])
        #expect(try await service.person("zoe@atelier.example").contact != nil)
    }

    // MARK: Messages

    @Test func logsOnceThenChangesAssociations() async throws {
        let (hubspot, service, _) = make()
        let before = try await service.messageStatus(message)
        #expect(before.logged == nil && before.suggestions.map(\.id) == [.init(.contacts, "501"), .init(.companies, "301"), .init(.deals, "401")])
        #expect(hubspot.writes.isEmpty)

        let logged = try await service.log(message, to: before.suggestions.map(\.id))
        #expect(logged.records.map(\.label) == ["Priya Raman", "Northwind Traders", "Northwind — analytics rollout"])
        #expect(logged.url?.path().hasSuffix("/record/0-1/501") == true)
        #expect(hubspot.writes == [.createEmail(id: logged.emailID, records: Set(before.suggestions.map(\.id)))])
        #expect(try await service.messageStatus(message).logged == logged)

        let changed = try await service.log(message, to: [.init(.contacts, "501"), .init(.contacts, "502")])
        #expect(changed.emailID == logged.emailID && Set(changed.records.map(\.id)) == [.init(.contacts, "501"), .init(.contacts, "502")])
        #expect(hubspot.writes.dropFirst().allSatisfy { if case .createEmail = $0 { false } else { true } })
        #expect(Set(hubspot.writes.dropFirst()) == [.associate(email: logged.emailID, .init(.contacts, "502")),
                                                   .dissociate(email: logged.emailID, .init(.companies, "301")),
                                                   .dissociate(email: logged.emailID, .init(.deals, "401"))])
    }

    @Test func findsWhatAColleagueLogged() async throws {
        let (hubspot, service, logged) = make()
        let original = try #require(dataset.messages.filter { $0.from.email == "sam@contoso.example" && $0.location == .role(.inbox) }.max { $0.date < $1.date })
        let status = try await service.messageStatus(LoggableMessage(messageID: original.rfcMessageID, subject: "Re: " + original.subject,
                                                                     date: original.date.addingTimeInterval(90), sent: false, from: original.from, to: original.to))
        #expect(status.logged?.emailID == "801" && status.logged?.records.map(\.id) == [.init(.contacts, "502"), .init(.companies, "302")])
        #expect(try await logged.loggedEmail(original.rfcMessageID) == "801")
        #expect(hubspot.writes.isEmpty)
    }

    @Test func deletedRecordIsForgotten() async throws {
        let (hubspot, service, logged) = make()
        try await logged.rememberLoggedEmail(message.key, "12345")
        #expect(try await service.messageStatus(message).logged == nil)
        #expect(try await logged.loggedEmail(message.key) == nil)
        _ = try await service.log(message, to: [])
        #expect(hubspot.writes.count == 1)
    }

    /// The answer to the first attempt was lost. The second one must find the record, not make another.
    @Test func retryDoesNotDuplicate() async throws {
        let (hubspot, service, logged) = make()
        _ = try await service.messageStatus(message)
        _ = try await service.log(message, to: [.init(.contacts, "501")])
        try await logged.rememberLoggedEmail(message.key, nil)
        _ = try await service.messageStatus(message)
        _ = try await service.log(message, to: [.init(.contacts, "501")])
        #expect(hubspot.writes.count == 1)
    }

    @Test func failedLookupDoesNotDuplicate() async throws {
        let (hubspot, service, logged) = make()
        hubspot.failNext(500)
        await #expect(throws: HubspotError.self) { try await service.log(message, to: []) }
        try await logged.rememberLoggedEmail(message.key, "801")
        hubspot.failNext(500)
        await #expect(throws: HubspotError.self) { try await service.log(message, to: []) }
        #expect(hubspot.writes.isEmpty)
    }

    @Test func suggestionsLeaveOutYourOwnSide() async throws {
        let (hubspot, service, _) = make()
        let records = await service.suggest([me.email, "colleague@zestmail.example", "SAM@contoso.example", "sam@contoso.example", "maya@contoso.example"])
        #expect(records.map(\.id) == [.init(.contacts, "502"), .init(.companies, "302"), .init(.deals, "403"), .init(.contacts, "503")])
        #expect(hubspot.requests.count { $0.hasSuffix("contacts/search") } == 2)
    }

    @Test func offlineIsAnError() async throws {
        let (hubspot, service, _) = make()
        hubspot.setOffline(true)
        await #expect(throws: URLError.self) { try await service.messageStatus(message) }
        hubspot.setOffline(false)
        #expect(try await service.messageStatus(message).suggestions.count == 3)
    }
}

/// Answers by a closure; records the requests.
private final class Gate: HTTPTransport {
    private let log = Mutex<[URLRequest]>([])
    private let answer: @Sendable (URLRequest) async throws -> (Int, String)
    init(_ answer: @escaping @Sendable (URLRequest) async throws -> (Int, String)) { self.answer = answer }
    var requests: [URLRequest] { log.withLock { $0 } }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        log.withLock { $0.append(request) }
        let (status, body) = try await answer(request)
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
