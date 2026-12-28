import ZestAuth
import ZestCore
import Foundation
import Testing
@testable import ZestGmail

@Suite struct GmailBackendTests {
    @Test func capabilities() async throws {
        let backend = try makeBackend(transport: StubTransport { _ in .init() }, store: InMemoryTokenStore(validTokens()))
        #expect(backend.capabilities == BackendCapabilities(containerKind: .labels, serverThreads: true,
                                                            syncScope: .account, keepsSentCopy: true, customLabels: true,
                                                            searchesFilenames: true, managesMailboxes: true, listHeaderBatch: 25, prefetchConcurrency: 3))
    }

    // MARK: - Labels

    @Test func labelMapping() async throws {
        let transport = StubTransport { request in
            switch request.path {
            case "/gmail/v1/users/me/labels": return .json(Fixture.labelsList)
            case "/gmail/v1/users/me/labels/INBOX":
                return .json(Fixture.label("INBOX", name: "INBOX", type: "system", total: 1200, unread: 7))
            case "/gmail/v1/users/me/labels/Label_1":
                return .json(Fixture.label("Label_1", name: "Клиенты", type: "user", total: 40, unread: 2))
            case "/gmail/v1/users/me/labels/SPAM":
                return .json(#"{"error":{"code":500,"message":"Backend Error","status":"INTERNAL"}}"#, status: 400)
            default:
                let id = String(request.path.split(separator: "/").last ?? "")
                return .json(Fixture.label(id, name: id, type: "system", total: 1, unread: 0))
            }
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        let mailboxes = try await backend.listMailboxes()

        #expect(mailboxes.map(\.id.rawValue) == [
            "INBOX", "STARRED", "SENT", "DRAFT", "ZEST_ALL_MAIL", "SPAM", "TRASH", "Label_3", "Label_1", "Label_2", // Latin before Cyrillic, a parent before its children
        ])
        let byID = Dictionary(uniqueKeysWithValues: mailboxes.map { ($0.id.rawValue, $0) })
        #expect(byID["INBOX"] == RemoteMailbox(id: RemoteMailboxID("INBOX"), name: "Inbox", kind: .labels,
                                               role: .inbox, unreadCount: 7, totalCount: 1200))
        #expect(byID["SENT"]?.role == .sent)
        #expect(byID["DRAFT"]?.role == .drafts)
        #expect(byID["TRASH"]?.role == .trash)
        #expect(byID["SPAM"]?.role == .junk)
        #expect(byID["SPAM"]?.unreadCount == nil) // no counter received, the list is there anyway
        #expect(byID["STARRED"]?.role == .flagged)
        #expect(byID["ZEST_ALL_MAIL"]?.role == .all)
        #expect(mailboxes.allSatisfy { $0.kind == .labels })
        #expect(byID["Label_1"] == RemoteMailbox(id: RemoteMailboxID("Label_1"), name: "Клиенты", kind: .labels,
                                                 unreadCount: 2, totalCount: 40))
        #expect(byID["Label_2"]?.name == "Acme")
        #expect(byID["Label_2"]?.parentID == RemoteMailboxID("Label_1"))
        #expect(byID["Label_2"]?.role == nil)
        // There is no parent for "Orphan": the name stays full, without a parent
        #expect(byID["Label_3"]?.name == "Orphan/Child")
        #expect(byID["Label_3"]?.parentID == nil)
        for hidden in ["UNREAD", "IMPORTANT", "CHAT", "CATEGORY_FORUMS", "CATEGORY_PERSONAL"] {
            #expect(byID[hidden] == nil)
        }
        // Counters are not requested for hidden labels
        #expect(transport.requests(to: gmailURL + "labels/UNREAD").isEmpty)
        #expect(transport.requests(to: gmailURL + "labels/CATEGORY_FORUMS").isEmpty)
    }

    // MARK: - Headers

    @Test func headerMappingFromMetadata() throws {
        let message = try JSONDecoder().decode(GmailMessage.self, from: Data(Fixture.metadataMessage.utf8))
        let header = GmailHeaderMapper.header(from: message)

        #expect(header.id == RemoteMessageID("18c1f0a2b3c4d5e6"))
        #expect(header.threadID == RemoteThreadID("18c1f0a2b3c4d5e0"))
        #expect(header.mailboxes == [RemoteMailboxID("INBOX"), RemoteMailboxID("Label_1"), RemoteMailboxID("ZEST_ALL_MAIL")])
        #expect(header.subject == "Договор № 42")
        #expect(header.from == [EmailAddress(name: "Иван Петров", email: "ivan@example.ru")])
        #expect(header.to == [
            EmailAddress(name: "Doe, John", email: "john@example.com"),
            EmailAddress(name: "André", email: "andre@example.fr"),
            EmailAddress(email: "plain@example.org"),
        ])
        #expect(header.cc == [EmailAddress(name: "Мария Иванова", email: "maria@example.ru")])
        #expect(header.preview == "Привет! Посмотри договор & счёт. It's \"urgent\" <3 😀")
        #expect(header.date == Date(timeIntervalSince1970: 1_734_789_600))
        #expect(header.size == 48213)
        #expect(header.rfcMessageID == "CAF=abc123@mail.gmail.com")
        #expect(header.inReplyTo == "prev-1@example.ru")
        #expect(header.references == ["root-0@example.ru", "prev-1@example.ru"])
        #expect(header.isRead == false)
        #expect(header.isFlagged == false)
        #expect(header.isDraft == false)
        #expect(header.isAnswered == false)
        #expect(header.hasAttachments == true) // multipart/mixed
    }

    @Test func flagsAndTrashMembership() throws {
        let read = try JSONDecoder().decode(GmailMessage.self, from: Data(Fixture.shortMessage(id: "a").utf8))
        let header = GmailHeaderMapper.header(from: read)
        #expect(header.isRead && header.isFlagged)
        #expect(header.hasAttachments == false)
        #expect(header.mailboxes.contains(RemoteMailboxID("ZEST_ALL_MAIL")))

        let trashed = try JSONDecoder().decode(GmailMessage.self,
                                               from: Data(Fixture.shortMessage(id: "b", labels: ["TRASH", "DRAFT"]).utf8))
        let trashedHeader = GmailHeaderMapper.header(from: trashed)
        #expect(trashedHeader.isDraft)
        #expect(trashedHeader.mailboxes == [RemoteMailboxID("TRASH"), RemoteMailboxID("DRAFT")])
    }

    @Test func attachmentsFromPartsWhenPresent() throws {
        let json = #"""
        {"id":"x","payload":{"mimeType":"multipart/mixed","parts":[
          {"partId":"0","mimeType":"text/plain","filename":"","body":{"size":10}},
          {"partId":"1","mimeType":"application/pdf","filename":"счёт.pdf","body":{"attachmentId":"ANGj","size":2000}}]}}
        """#
        let message = try JSONDecoder().decode(GmailMessage.self, from: Data(json.utf8))
        #expect(GmailHeaderMapper.hasAttachments(message.payload))
        let alternative = #"{"id":"y","payload":{"mimeType":"multipart/mixed","parts":[{"mimeType":"text/plain","filename":""}]}}"#
        let plain = try JSONDecoder().decode(GmailMessage.self, from: Data(alternative.utf8))
        #expect(!GmailHeaderMapper.hasAttachments(plain.payload))
    }

    // MARK: - Pages

    @Test func pagePassesTokensAndKeepsListOrder() async throws {
        let ids = ["m5", "m4", "m3", "m2", "m1", "m0", "n9", "n8", "n7", "n6", "n5", "n4"]
        let transport = StubTransport { request in
            if request.path == "/gmail/v1/users/me/messages" {
                let refs = ids.map { #"{"id":"\#($0)","threadId":"t-\#($0)"}"# }.joined(separator: ",")
                return .json(#"{"messages":[\#(refs)],"nextPageToken":"next/page+2","resultSizeEstimate":120}"#)
            }
            let id = String(request.path.split(separator: "/").last!)
            // Responses arrive out of order
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...30)))
            if id == "n9" { return .json(#"{"error":{"code":404,"message":"Requested entity was not found.","status":"NOT_FOUND"}}"#, status: 404) }
            return .json(Fixture.shortMessage(id: id, labels: ["INBOX"]))
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        let page = try await backend.page(of: RemoteMailboxID("INBOX"), before: PageToken("tok+/=1"), limit: 12)

        #expect(page.nextToken == PageToken("next/page+2"))
        #expect(page.headers.map(\.id.rawValue) == ids.filter { $0 != "n9" })

        let list = try #require(transport.requests(to: gmailURL + "messages?").first)
        #expect(list.query("labelIds") == ["INBOX"])
        #expect(list.query("maxResults") == ["12"])
        #expect(list.query("pageToken") == ["tok+/=1"])
        #expect(list.url!.absoluteString.contains("pageToken=tok%2B%2F%3D1"))
        #expect(list.query("includeSpamTrash").isEmpty)
        #expect(list.bearer == "Bearer old-access")

        let get = try #require(transport.requests(to: gmailURL + "messages/m5").first)
        #expect(get.query("format") == ["metadata"])
        #expect(get.query("metadataHeaders") == ["From", "To", "Cc", "Subject", "Date", "Message-ID", "In-Reply-To", "References",
                                                 "Content-Type", "List-Id", "List-Unsubscribe", "Precedence", "Auto-Submitted"])
    }

    /// Headers as format=metadata returns them for a newsletter: names in the sender's case, folded values.
    @Test func mailingListInMetadata() async throws {
        let letter = #"""
        {"id":"m1","threadId":"t1","labelIds":["INBOX","CATEGORY_PROMOTIONS"],"internalDate":"1734700000000","payload":{"mimeType":"multipart/alternative","headers":[
          {"name":"From","value":"Weekly <news@weekly.example>"},{"name":"List-ID","value":"Weekly <Letter.Weekly.example>"},
          {"name":"list-unsubscribe","value":"<mailto:leave@weekly.example>,\r\n <https://weekly.example/u>"},{"name":"Precedence","value":"bulk"}]}}
        """#
        let transport = StubTransport { request in
            switch request.url!.lastPathComponent {
            case "m1": .json(letter)
            case "m2": .json(Fixture.shortMessage(id: "m2"))
            default: .json(#"{"error":{"code":404,"message":"Not Found"}}"#, status: 404)
            }
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        #expect(backend.capabilities.listHeaderBatch > 0)
        let found = try await backend.fetchListHeaders([.init("m1"), .init("m2"), .init("gone")])
        #expect(found == [.init("m1"): ListHeaders(listID: "letter.weekly.example", offersUnsubscribe: true, isBulk: true), .init("m2"): ListHeaders()])
        #expect(transport.requests.allSatisfy { $0.query("format") == ["metadata"] })
    }

    @Test func allMailAndTrashQueries() async throws {
        let transport = StubTransport { _ in .json(#"{"resultSizeEstimate":0}"#) }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        let all = try await backend.page(of: RemoteMailboxID("ZEST_ALL_MAIL"), before: nil, limit: 50)
        #expect(all.headers.isEmpty && all.nextToken == nil)
        let trash = try await backend.page(of: RemoteMailboxID("TRASH"), before: nil, limit: 9999)
        let requests = transport.requests
        #expect(trash.headers.isEmpty)
        #expect(requests[0].query("labelIds").isEmpty)
        #expect(requests[0].query("pageToken").isEmpty)
        #expect(requests[1].query("labelIds") == ["TRASH"])
        #expect(requests[1].query("includeSpamTrash") == ["true"])
        #expect(requests[1].query("maxResults") == ["500"])
    }

    // MARK: - Raw message

    @Test func rawIsBase64URLDecoded() async throws {
        var original = Data("From: Иван <ivan@example.ru>\r\nSubject: Тест\r\n\r\nПривет\r\n".utf8)
        original.append(contentsOf: [0xFB, 0xFF, 0xFE, 0x3E]) // gives "-" and "_" in base64url
        let encoded = Base64URL.encode(original)
        #expect(encoded.contains("-") || encoded.contains("_"))
        #expect(!encoded.contains("="))
        let transport = StubTransport { request in
            #expect(request.path == "/gmail/v1/users/me/messages/abc123")
            #expect(request.query("format") == ["raw"])
            return .json(#"{"id":"abc123","threadId":"t","labelIds":["INBOX"],"snippet":"","sizeEstimate":99,"raw":"\#(encoded)"}"#)
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        #expect(try await backend.fetchRaw(RemoteMessageID("abc123")) == original)
    }

    @Test func base64URLAcceptsPadding() {
        #expect(Base64URL.decode("YWI=") == Data("ab".utf8))
        #expect(Base64URL.decode("YWI") == Data("ab".utf8))
        #expect(Base64URL.decode("-__-") == Data([0xFB, 0xFF, 0xFE]))
    }

    // MARK: - 401 and errors

    @Test func unauthorizedRefreshesAndRetries() async throws {
        let refreshes = Recorder<Int>()
        let transport = StubTransport { request in
            if request.url?.absoluteString == tokenURL { refreshes.append(1); return refreshReply() }
            if request.bearer == "Bearer old-access" {
                return .json(#"{"error":{"code":401,"message":"Request had invalid authentication credentials.","status":"UNAUTHENTICATED"}}"#, status: 401)
            }
            return .json(#"{"labels":[]}"#)
        }
        let store = InMemoryTokenStore(validTokens())
        let backend = try makeBackend(transport: transport, store: store)
        _ = try await backend.listMailboxes()
        #expect(refreshes.count == 1)
        #expect(transport.requests.last?.bearer == "Bearer new-access")
        #expect(try store.load()?.accessToken == "new-access")
    }

    @Test func unauthorizedAfterRefreshNeedsSignIn() async throws {
        let transport = StubTransport { request in
            if request.url?.absoluteString == tokenURL { return refreshReply() }
            return .json(#"{"error":{"code":401,"message":"no","status":"UNAUTHENTICATED"}}"#, status: 401)
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        await #expect(throws: BackendError.authenticationRequired) { _ = try await backend.listMailboxes() }
        #expect(transport.requests(to: tokenURL).count == 1)
    }

    @Test func revokedRefreshTokenNeedsSignIn() async throws {
        let transport = StubTransport { request in
            if request.url?.absoluteString == tokenURL {
                return .json(#"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#, status: 400)
            }
            return .json(#"{"labels":[]}"#)
        }
        let store = InMemoryTokenStore(expiredTokens())
        let backend = try makeBackend(transport: transport, store: store)
        await #expect(throws: BackendError.authenticationRequired) { _ = try await backend.fetchRaw(RemoteMessageID("x")) }
        #expect(try store.load() == nil)
        #expect(transport.requests(to: gmailURL).isEmpty)
    }

    @Test func notFound() async throws {
        let transport = StubTransport { _ in
            .json(#"{"error":{"code":404,"message":"Requested entity was not found.","errors":[{"message":"Requested entity was not found.","domain":"global","reason":"notFound"}],"status":"NOT_FOUND"}}"#, status: 404)
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        await #expect(throws: BackendError.notFound) { _ = try await backend.fetchRaw(RemoteMessageID("gone")) }
    }

    @Test func rateLimitRetriesThenGivesUp() async throws {
        let sleeps = Recorder<TimeInterval>()
        let transport = StubTransport { _ in
            .json(#"{"error":{"code":429,"message":"Too many concurrent requests for user","errors":[{"domain":"global","reason":"rateLimitExceeded"}],"status":"RESOURCE_EXHAUSTED"}}"#,
                  status: 429, headers: ["Retry-After": "7"])
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()), sleeps: sleeps)
        await #expect(throws: BackendError.rateLimited(retryAfter: 7)) { _ = try await backend.listMailboxes() }
        #expect(sleeps.all == [7, 7, 7, 7])
        #expect(transport.requests.count == GmailBackend.maxRetries + 1)
    }

    @Test func forbiddenRateLimitIsRetriedWithBackoff() async throws {
        let sleeps = Recorder<TimeInterval>()
        let calls = Recorder<Int>()
        let transport = StubTransport { _ in
            calls.append(1)
            if calls.count == 1 {
                return .json(#"{"error":{"code":403,"message":"User Rate Limit Exceeded","errors":[{"message":"User Rate Limit Exceeded","domain":"usageLimits","reason":"userRateLimitExceeded"}],"status":"PERMISSION_DENIED"}}"#, status: 403)
            }
            return .json(#"{"labels":[]}"#)
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()), sleeps: sleeps)
        #expect(try await backend.listMailboxes().map(\.id.rawValue) == ["ZEST_ALL_MAIL"])
        #expect(sleeps.count == 1)
        #expect((1..<2).contains(sleeps.all[0]))
    }

    @Test func forbiddenWithoutRateLimitIsServerError() async throws {
        let transport = StubTransport { _ in
            .json(#"{"error":{"code":403,"message":"Request had insufficient authentication scopes.","errors":[{"domain":"global","reason":"insufficientPermissions"}],"status":"PERMISSION_DENIED"}}"#, status: 403)
        }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        await #expect(throws: BackendError.server(status: 403, message: "Request had insufficient authentication scopes.")) {
            _ = try await backend.listMailboxes()
        }
    }

    @Test func serverErrorAfterRetries() async throws {
        let sleeps = Recorder<TimeInterval>()
        let transport = StubTransport { _ in .json(#"{"error":{"code":503,"message":"Backend Error"}}"#, status: 503) }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()), sleeps: sleeps)
        await #expect(throws: BackendError.server(status: 503, message: "Backend Error")) { _ = try await backend.listMailboxes() }
        #expect(sleeps.count == GmailBackend.maxRetries)
    }

    @Test func networkDownIsOffline() async throws {
        let transport = StubTransport { _ in throw URLError(.notConnectedToInternet) }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        await #expect(throws: BackendError.offline) { _ = try await backend.listMailboxes() }
    }

    @Test func urlCancellationIsCancellation() async throws {
        let transport = StubTransport { _ in throw URLError(.cancelled) }
        let backend = try makeBackend(transport: transport, store: InMemoryTokenStore(validTokens()))
        await #expect(throws: CancellationError.self) { _ = try await backend.listMailboxes() }
    }
}
