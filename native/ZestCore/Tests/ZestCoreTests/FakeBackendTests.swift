import Foundation
import Testing
import ZestCore

// Every test runs in both FakeBackend modes.

private let modes: [ContainerKind] = [.labels, .folders]
private let fixedNow = Date(timeIntervalSince1970: 1_766_300_000)

private func makeBackend(_ mode: ContainerKind) -> FakeBackend {
    FakeBackend(mode: mode, dataset: .sample(now: fixedNow))
}

/// All headers of a container, page by page.
private func allHeaders(_ backend: FakeBackend, _ mailbox: RemoteMailboxID, limit: Int) async throws
    -> (headers: [RemoteHeader], pages: Int) {
    var headers: [RemoteHeader] = []
    var token: PageToken?
    var pages = 0
    repeat {
        let page = try await backend.page(of: mailbox, before: token, limit: limit)
        headers += page.headers
        token = page.nextToken
        pages += 1
        #expect(pages < 1000, "Paging never ends")
    } while token != nil && pages < 1000
    return (headers, pages)
}

private func inboxID(_ backend: FakeBackend) async throws -> RemoteMailboxID {
    try #require(await backend.mailboxID(for: .inbox))
}

@Suite("Sample dataset")
struct SampleDatasetTests {
    @Test func hasExpectedVariety() {
        let dataset = FakeDataset.sample(now: fixedNow)
        #expect((100...140).contains(dataset.messages.count))
        #expect(dataset.messages.contains { $0.html != nil })
        #expect(dataset.messages.contains { !$0.attachments.isEmpty })
        #expect(dataset.messages.contains { $0.html?.contains("src=\"https://") == true })
        #expect(dataset.messages.contains { !$0.subject.unicodeScalars.allSatisfy(\.isASCII) })
        #expect(dataset.messages.contains { !$0.isRead })
        #expect(dataset.messages.contains { $0.isFlagged })
        #expect(Set(dataset.messages.map(\.key)).count == dataset.messages.count)
    }

    @Test func personalSetDiffersFromTheSample() {
        let work = FakeDataset.sample(now: fixedNow), home = FakeDataset.personal(now: fixedNow)
        #expect(home.messages == FakeDataset.personal(now: fixedNow).messages)
        #expect(home.owner.email != work.owner.email)
        #expect(Set(home.messages.map(\.subject)).isDisjoint(with: work.messages.map(\.subject)))
        #expect(Set(home.messages.map(\.rfcMessageID)).isDisjoint(with: work.messages.map(\.rfcMessageID)))
        #expect(Set(home.messages.map(\.key)).count == home.messages.count)
        #expect(home.messages.allSatisfy { $0.date <= fixedNow })
        // Replies point at the message they answer
        for reply in home.messages where reply.replyTo != nil {
            let original = home.messages.first { $0.key == reply.replyTo }
            #expect(original.map { "Re: " + $0.subject } == reply.subject)
        }
    }

    @Test func isDeterministic() {
        let a = FakeDataset.sample(now: fixedNow), b = FakeDataset.sample(now: fixedNow)
        #expect(a.messages == b.messages)
    }
}

@Suite("FakeBackend")
struct FakeBackendTests {
    @Test(arguments: modes)
    func capabilitiesMatchMode(_ mode: ContainerKind) {
        let backend = makeBackend(mode)
        #expect(backend.capabilities.containerKind == mode)
        #expect(backend.capabilities.customLabels == (mode == .labels))
    }

    @Test(arguments: modes)
    func listsMailboxesWithRolesAndTree(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let mailboxes = try await backend.listMailboxes()
        let roles = Set(mailboxes.compactMap(\.role))
        #expect(roles.isSuperset(of: [.inbox, .sent, .drafts, .trash, .junk]))
        if mode == .labels {
            #expect(roles.isSuperset(of: [.flagged, .all]))
            #expect(!roles.contains(.archive))
        } else {
            #expect(roles.contains(.archive))
            #expect(!roles.contains(.flagged) && !roles.contains(.all))
        }
        #expect(mailboxes.allSatisfy { $0.kind == mode })
        #expect(Set(mailboxes.map(\.id)).count == mailboxes.count)
        // The tree of custom containers: the parent exists.
        let ids = Set(mailboxes.map(\.id))
        let child = try #require(mailboxes.first { $0.name == "Projects" })
        let parentID = try #require(child.parentID)
        #expect(ids.contains(parentID))
        #expect(mailboxes.first { $0.id == parentID }?.name == "Work")
    }

    @Test(arguments: modes)
    func pagesThroughInboxWithoutGapsOrDuplicates(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let inbox = try await inboxID(backend)
        let total = try #require(try await backend.listMailboxes().first { $0.id == inbox }?.totalCount)
        #expect(total > 50)

        let first = try await backend.page(of: inbox, before: nil, limit: 7)
        #expect(first.headers.count == 7)
        #expect(first.nextToken != nil)

        let (headers, pages) = try await allHeaders(backend, inbox, limit: 7)
        #expect(headers.count == total)
        #expect(Set(headers.map(\.id)).count == headers.count)
        #expect(pages == (total + 6) / 7)
        // The pages together equal one big request.
        let single = try await backend.page(of: inbox, before: nil, limit: 1000)
        #expect(single.headers.map(\.id) == headers.map(\.id))
        #expect(single.nextToken == nil)
    }

    @Test(arguments: modes)
    func ordersNewestFirstAcrossPages(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        for mailbox in try await backend.listMailboxes() {
            let (headers, _) = try await allHeaders(backend, mailbox.id, limit: 5)
            let dates = headers.map(\.date)
            #expect(dates == dates.sorted(by: >), "Not newest-first in \(mailbox.name)")
        }
    }

    @Test(arguments: modes)
    func lastPageHasNoToken(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let drafts = try #require(await backend.mailboxID(for: .drafts))
        let page = try await backend.page(of: drafts, before: nil, limit: 50)
        #expect(!page.headers.isEmpty)
        #expect(page.nextToken == nil)
    }

    @Test(arguments: modes)
    func mailboxMembershipFollowsMode(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let dataset = FakeDataset.sample(now: fixedNow)
        var seen: [RemoteMessageID: Set<RemoteMailboxID>] = [:]
        for mailbox in try await backend.listMailboxes() {
            for header in try await allHeaders(backend, mailbox.id, limit: 50).headers {
                seen[header.id, default: []].insert(mailbox.id)
                #expect(header.mailboxes.contains(mailbox.id))
            }
        }
        #expect(seen.count == dataset.messages.count)
        switch mode {
        case .folders:
            #expect(seen.values.allSatisfy { $0.count == 1 }, "Folders: every message is in exactly one")
        case .labels:
            #expect(seen.values.contains { $0.count >= 3 }, "Labels: a message can carry several")
            let flagged = try #require(await backend.mailboxID(for: .flagged))
            let inbox = try await inboxID(backend)
            let flaggedHeaders = try await allHeaders(backend, flagged, limit: 50).headers
            #expect(!flaggedHeaders.isEmpty)
            #expect(flaggedHeaders.allSatisfy { $0.isFlagged })
            // A message from "Inbox" with a custom label is visible in both containers.
            let work = try #require(await backend.mailboxID(forPath: "Work"))
            #expect(seen.values.contains { $0.contains(inbox) && $0.contains(work) })
        }
    }

    @Test(arguments: modes)
    func unreadCountsMatchHeaders(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        for mailbox in try await backend.listMailboxes() {
            let headers = try await allHeaders(backend, mailbox.id, limit: 50).headers
            #expect(mailbox.unreadCount == headers.filter { !$0.isRead }.count)
            #expect(mailbox.totalCount == headers.count)
        }
    }

    @Test(arguments: modes)
    func rejectsUnknownMailboxAndBadToken(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        await #expect(throws: BackendError.notFound) {
            _ = try await backend.page(of: RemoteMailboxID("nope"), before: nil, limit: 10)
        }
        let inbox = try await inboxID(backend)
        await #expect(throws: BackendError.self) {
            _ = try await backend.page(of: inbox, before: PageToken("%%%"), limit: 10)
        }
        await #expect(throws: BackendError.notFound) {
            _ = try await backend.fetchRaw(RemoteMessageID("nope"))
        }
    }

    // MARK: Raw message

    @Test(arguments: modes)
    func fetchRawReturnsWellFormedMessage(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let inbox = try await inboxID(backend)
        for header in try await backend.page(of: inbox, before: nil, limit: 20).headers {
            let raw = try await backend.fetchRaw(header.id)
            let text = try #require(String(data: raw, encoding: .utf8))
            #expect(text.unicodeScalars.allSatisfy { $0.isASCII }, "Raw message must be 7-bit")
            let parts = text.components(separatedBy: "\r\n\r\n")
            #expect(parts.count >= 2)
            let headers = RawHeaders(parts[0])
            #expect(headers["Message-ID"] == "<\(header.rfcMessageID ?? "")>")
            #expect(headers["MIME-Version"] == "1.0")
            #expect(headers["Date"] != nil)
            #expect(decodeEncodedWords(headers["Subject"] ?? "") == header.subject)
            #expect(raw.count == header.size)
            // No bare LFs.
            #expect(!text.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        }
    }

    @Test(arguments: modes)
    func fetchRawCarriesHtmlAttachmentsAndRemoteImages(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let inbox = try await inboxID(backend)
        let headers = try await allHeaders(backend, inbox, limit: 50).headers

        let withAttachment = try #require(headers.first { $0.hasAttachments })
        let raw = try #require(String(data: try await backend.fetchRaw(withAttachment.id), encoding: .utf8))
        #expect(raw.contains("Content-Type: multipart/mixed"))
        #expect(raw.contains("Content-Disposition: attachment; filename=\"Q4 report.pdf\""))
        #expect(raw.contains("filename*=utf-8''%D0%97")) // "Заметки.txt" per RFC 2231
        let pdf = try #require(base64Section(raw, after: "filename=\"Q4 report.pdf\""))
        #expect(String(data: pdf, encoding: .utf8)?.hasPrefix("%PDF-1.4") == true)

        var foundRemoteImage = false
        for header in headers {
            let text = try #require(String(data: try await backend.fetchRaw(header.id), encoding: .utf8))
            guard text.contains("text/html") else { continue }
            #expect(text.contains("multipart/alternative"))
            if let html = base64Section(text, after: "Content-Type: text/html"),
               String(data: html, encoding: .utf8)?.contains("src=\"https://") == true {
                foundRemoteImage = true
            }
        }
        #expect(foundRemoteImage)
    }

    @Test(arguments: modes)
    func replyCarriesReferences(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let sent = try #require(await backend.mailboxID(for: .sent))
        let headers = try await allHeaders(backend, sent, limit: 50).headers
        let reply = try #require(headers.first { !$0.references.isEmpty })
        let raw = try #require(String(data: try await backend.fetchRaw(reply.id), encoding: .utf8))
        #expect(raw.contains("In-Reply-To: <\(reply.inReplyTo ?? "?")>"))
        #expect((reply.threadID != nil) == backend.capabilities.serverThreads)
    }

    // MARK: Knobs

    @Test(arguments: modes)
    func injectedFailureIsOneShot(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let inbox = try await inboxID(backend)
        await backend.injectFailure(.offline, for: .page)
        await #expect(throws: BackendError.offline) {
            _ = try await backend.page(of: inbox, before: nil, limit: 5)
        }
        let page = try await backend.page(of: inbox, before: nil, limit: 5)
        #expect(page.headers.count == 5)
        #expect(await backend.callCount(.page) == 2)

        await backend.injectFailure(.authenticationRequired, for: .listMailboxes, count: 2)
        for _ in 0..<2 {
            await #expect(throws: BackendError.authenticationRequired) { _ = try await backend.listMailboxes() }
        }
        _ = try await backend.listMailboxes()
    }

    @Test(arguments: modes)
    func delayIsCancellable(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        await backend.setDelay(.seconds(30))
        let inbox = try await inboxID(backend)
        let task = Task { try await backend.page(of: inbox, before: nil, limit: 5) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test(arguments: modes)
    func setReadAndFlaggedUpdateState(_ mode: ContainerKind) async throws {
        let backend = makeBackend(mode)
        let inbox = try await inboxID(backend)
        let unreadBefore = try #require(try await backend.listMailboxes().first { $0.id == inbox }?.unreadCount)
        let target = try #require(try await allHeaders(backend, inbox, limit: 50).headers.first { !$0.isRead })
        try await backend.apply(.setRead([target.id], true))
        try await backend.apply(.setRead([target.id], true)) // idempotent
        let unreadAfter = try await backend.listMailboxes().first { $0.id == inbox }?.unreadCount
        #expect(unreadAfter == unreadBefore - 1)

        try await backend.apply(.setFlagged([target.id], true))
        let updated = try await allHeaders(backend, inbox, limit: 50).headers.first { $0.id == target.id }
        #expect(updated?.isFlagged == true)
        if let flagged = await backend.mailboxID(for: .flagged) {
            #expect(updated?.mailboxes.contains(flagged) == true)
        }
    }
}

@Suite("FakeConnector")
struct FakeConnectorTests {
    @Test(arguments: modes)
    func restoreSignOutSignIn(_ mode: ContainerKind) async throws {
        let connector = FakeConnector(mode: mode, dataset: .sample(now: fixedNow), signInDelay: .zero)
        let restored = try #require(await connector.restore().first)
        #expect(restored.kind == (mode == .labels ? "fake-labels" : "fake-folders"))
        #expect(connector.kind == restored.kind)
        #expect(restored.backend.capabilities.containerKind == mode)
        await connector.signOut(email: restored.email)
        #expect(await connector.restore().isEmpty)

        await connector.failNextSignIn(with: BackendError.offline)
        await #expect(throws: BackendError.offline) { _ = try await connector.signIn() }
        let account = try await connector.signIn()
        #expect(account.email == "alex@zestmail.example")
        #expect(await connector.restore().count == 1)
        // Signing in to a connected mailbox does not duplicate it
        #expect(try await connector.signIn().email == account.email)
        #expect(await connector.restore().count == 1)
    }

    @Test(arguments: modes)
    func severalMailboxes(_ mode: ContainerKind) async throws {
        let work = "alex@zestmail.example", home = "alex.morgan@home.example"
        let connector = FakeConnector(mode: mode, datasets: FakeDataset.demoMailboxes(now: fixedNow), signInDelay: .zero)
        #expect(connector.mailboxes.map(\.email) == [work, home])
        #expect(await connector.restore().map(\.email) == [work])
        #expect(try await connector.signIn().email == home)
        #expect(await connector.restore().map(\.email) == [work, home])

        // Each mailbox has its own server
        #expect(connector.backend(for: work) === connector.backend)
        let second = try #require(connector.backend(for: "Alex.Morgan@home.example"))
        #expect(second !== connector.backend)
        let id = try await inboxID(second)
        let subjects = try await allHeaders(second, id, limit: 50).headers.map(\.subject)
        #expect(subjects.contains("Sunday lunch?"))
        #expect(await connector.backend.callCount(.page) == 0)

        await connector.signOut(email: work)
        #expect(await connector.restore().map(\.email) == [home])
        #expect(try await connector.signIn().email == work)
    }

    @Test func signInToTheExpectedMailbox() async throws {
        let work = "alex@zestmail.example", home = "alex.morgan@home.example"
        let connector = FakeConnector(mode: .labels, datasets: FakeDataset.demoMailboxes(now: fixedNow), signInDelay: .zero)
        #expect(try await connector.signIn(expecting: "ALEX@zestmail.example").email == work)
        #expect(await connector.restore().map(\.email) == [work])
        // An unknown address is no hint
        #expect(try await connector.signIn(expecting: "who@example.com").email == home)
        await connector.signOut(email: work)
        await connector.signOut(email: home)
        #expect(try await connector.signIn(expecting: home).email == home)
        #expect(try await connector.signIn(expecting: nil).email == work)
    }

    /// A connector written before the hint existed.
    @Test func hintIsOptionalForConnectors() async throws {
        struct Old: BrowserSignInConnector {
            let base: FakeConnector
            var kind: String { base.kind }
            func restore() async -> [ConnectedAccount] { await base.restore() }
            func signOut(email: String) async { await base.signOut(email: email) }
            func signIn() async throws -> ConnectedAccount { try await base.signIn() }
        }
        let old: any BrowserSignInConnector = Old(base: FakeConnector(mode: .labels, dataset: .sample(now: fixedNow), signInDelay: .zero))
        #expect(try await old.signIn(expecting: "who@example.com").email == "alex@zestmail.example")
    }
}

// MARK: - Parsing helpers (minimal, only for checking the built message)

private struct RawHeaders {
    private var values: [String: String] = [:]
    init(_ block: String) {
        // Unfold continued lines (RFC 5322 folding).
        let unfolded = block.replacingOccurrences(of: "\r\n ", with: " ")
        for line in unfolded.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).lowercased()
            if values[name] == nil {
                values[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
    }
    subscript(name: String) -> String? { values[name.lowercased()] }
}

/// Decodes =?UTF-8?B?...?= (adjacent words are joined without a space, as RFC 2047 requires).
private func decodeEncodedWords(_ value: String) -> String {
    guard value.contains("=?") else { return value }
    var bytes = Data()
    for word in value.split(separator: " ") {
        let text = String(word)
        guard text.hasPrefix("=?UTF-8?B?"), text.hasSuffix("?="),
              let data = Data(base64Encoded: String(text.dropFirst(10).dropLast(2)))
        else { return value }
        bytes.append(data)
    }
    return String(data: bytes, encoding: .utf8) ?? value
}

/// The base64 body of the part that follows the header with `marker`.
private func base64Section(_ raw: String, after marker: String) -> Data? {
    guard let range = raw.range(of: marker),
          let start = raw.range(of: "\r\n\r\n", range: range.upperBound..<raw.endIndex)
    else { return nil }
    let rest = raw[start.upperBound...]
    let end = rest.range(of: "\r\n--")?.lowerBound ?? rest.endIndex
    let base64 = rest[..<end].replacingOccurrences(of: "\r\n", with: "")
    return Data(base64Encoded: base64)
}
