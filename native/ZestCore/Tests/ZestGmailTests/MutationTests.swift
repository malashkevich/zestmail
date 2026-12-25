import ZestAuth
import ZestCore
import Foundation
import Testing
@testable import ZestGmail

private let noContent = StubTransport.Reply(status: 204)

@Suite struct MutationTests {
    @Test(arguments: [
        (Mutation.setRead(ids("a", "b", "a"), true), #"{"addLabelIds":[],"ids":["a","b"],"removeLabelIds":["UNREAD"]}"#),
        (.setRead(ids("a"), false), #"{"addLabelIds":["UNREAD"],"ids":["a"],"removeLabelIds":[]}"#),
        (.setFlagged(ids("a"), true), #"{"addLabelIds":["STARRED"],"ids":["a"],"removeLabelIds":[]}"#),
        (.setFlagged(ids("a"), false), #"{"addLabelIds":[],"ids":["a"],"removeLabelIds":["STARRED"]}"#),
        (.archive(ids("a")), #"{"addLabelIds":[],"ids":["a"],"removeLabelIds":["INBOX"]}"#),
        (.move(ids("a"), to: RemoteMailboxID("Label_1")), #"{"addLabelIds":["Label_1"],"ids":["a"],"removeLabelIds":["INBOX","SPAM","TRASH"]}"#),
        (.move(ids("a"), to: RemoteMailboxID("INBOX")), #"{"addLabelIds":["INBOX"],"ids":["a"],"removeLabelIds":["SPAM","TRASH"]}"#),
        (.move(ids("a"), to: RemoteMailboxID("SPAM")), #"{"addLabelIds":["SPAM"],"ids":["a"],"removeLabelIds":["INBOX","TRASH"]}"#),
        (.relabel(ids("a", "b"), add: [RemoteMailboxID("INBOX"), RemoteMailboxID("Label_1")], remove: [RemoteMailboxID("TRASH")]),
         #"{"addLabelIds":["INBOX","Label_1"],"ids":["a","b"],"removeLabelIds":["TRASH"]}"#),
        (.addToMailbox(ids("a"), RemoteMailboxID("Label_1")), #"{"addLabelIds":["Label_1"],"ids":["a"],"removeLabelIds":[]}"#),
        (.removeFromMailbox(ids("a"), RemoteMailboxID("Label_1")), #"{"addLabelIds":[],"ids":["a"],"removeLabelIds":["Label_1"]}"#),
    ])
    func batchModifyRequest(mutation: Mutation, body: String) async throws {
        let (backend, transport) = try makeBackend { _ in noContent }
        try await backend.apply(mutation)
        #expect(transport.requests.map(\.call) == ["POST messages/batchModify"])
        let request = try #require(transport.requests.first)
        #expect(request.bodyText == body)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.bearer == "Bearer old-access")
    }

    @Test func emptyMutationSendsNothing() async throws {
        let (backend, transport) = try makeBackend { _ in noContent }
        try await backend.apply(.archive([]))
        try await backend.apply(.trash([]))
        try await backend.apply(.relabel(ids("a"), add: [], remove: []))
        #expect(transport.requests.isEmpty)
    }

    /// The app has only gmail.modify, which cannot delete anything for good.
    @Test func permanentDeletionIsRefused() async throws {
        let (backend, transport) = try makeBackend { _ in noContent }
        #expect(!backend.capabilities.deletesPermanently)
        await #expect { try await backend.apply(.deletePermanently(ids("a"))) } throws: {
            if case BackendError.server(400, _) = $0 { true } else { false }
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func chunksByThousand() async throws {
        let (backend, transport) = try makeBackend { _ in noContent }
        let all = (0..<2001).map { RemoteMessageID("m\($0)") }
        try await backend.apply(.archive(all))
        struct Body: Decodable { var ids: [String] }
        let chunks = try transport.requests.map { try JSONDecoder().decode(Body.self, from: $0.httpBody ?? Data()).ids }
        #expect(chunks.map(\.count) == [1000, 1000, 1])
        #expect(chunks.flatMap { $0 } == all.map(\.rawValue))
    }

    @Test(arguments: [Mutation.trash(ids("a", "gone", "b")),
                      .move(ids("a", "gone", "b"), to: RemoteMailboxID("TRASH")),
                      .addToMailbox(ids("a", "gone", "b"), RemoteMailboxID("TRASH"))])
    func trashIsPerMessageAndSkipsMissing(mutation: Mutation) async throws {
        let (backend, transport) = try makeBackend { request in
            request.path.contains("gone") ? notFoundReply : .json(#"{"id":"x","threadId":"t","labelIds":["TRASH"]}"#)
        }
        try await backend.apply(mutation)
        #expect(Set(transport.requests.map(\.call)) == ["POST messages/a/trash", "POST messages/gone/trash", "POST messages/b/trash"])
        #expect(transport.requests.allSatisfy { $0.httpBody == nil })
    }

    @Test func largeTrashIsOneRequest() async throws {
        let (backend, transport) = try makeBackend { _ in noContent }
        try await backend.apply(.trash((0..<500).map { RemoteMessageID("m\($0)") }))
        #expect(transport.requests.map(\.call) == ["POST messages/batchModify"])
        #expect(transport.requests.first?.bodyText.contains(#""addLabelIds":["TRASH"]"#) == true)
    }

    @Test func largeTrashThatIsRefusedGoesOneByOne() async throws {
        let (backend, transport) = try makeBackend { request in
            request.path.hasSuffix("batchModify") ? .json(#"{"error":{"code":400,"message":"Invalid label: TRASH"}}"#, status: 400) : .json(#"{"id":"x"}"#)
        }
        try await backend.apply(.trash((0..<60).map { RemoteMessageID("m\($0)") }))
        #expect(transport.requests.filter { $0.path.hasSuffix("/trash") }.count == 60)
    }

    @Test func missingMessageInBatchFallsBackToSingleRequests() async throws {
        let (backend, transport) = try makeBackend { request in
            request.path.hasSuffix("batchModify") || request.path.contains("gone") ? notFoundReply : .json(#"{"id":"a"}"#)
        }
        try await backend.apply(.setRead(ids("a", "gone"), true))
        #expect(Set(transport.requests.map(\.call)) == ["POST messages/batchModify", "POST messages/a/modify", "POST messages/gone/modify"])
        #expect(transport.requests.last?.bodyText == #"{"addLabelIds":[],"removeLabelIds":["UNREAD"]}"#)
    }

    @Test(arguments: ["ZEST_ALL_MAIL", "SENT", "DRAFT", "UNREAD", "IMPORTANT", "CATEGORY_SOCIAL"])
    func unmodifiableContainersAreRejected(id: String) async throws {
        let (backend, transport) = try makeBackend { _ in noContent }
        let mailbox = RemoteMailboxID(id)
        for mutation in [Mutation.move(ids("a"), to: mailbox), .addToMailbox(ids("a"), mailbox), .removeFromMailbox(ids("a"), mailbox)] {
            await #expect { try await backend.apply(mutation) } throws: {
                if case BackendError.server(400, _) = $0 { true } else { false }
            }
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func errorsAreMapped() async throws {
        let (backend, _) = try makeBackend { _ in
            .json(#"{"error":{"code":400,"message":"Invalid label: Label_9","errors":[{"reason":"invalidArgument"}]}}"#, status: 400)
        }
        await #expect(throws: BackendError.server(status: 400, message: "Invalid label: Label_9")) {
            try await backend.apply(.addToMailbox(ids("a"), RemoteMailboxID("Label_9")))
        }
        let sleeps = Recorder<TimeInterval>()
        let (flaky, transport) = try makeBackend(sleeps: sleeps) { _ in .json("{}", status: 503) }
        await #expect(throws: BackendError.self) { try await flaky.apply(.archive(ids("a"))) }
        #expect(transport.requests.count == GmailBackend.maxRetries + 1) // labels are safe to retry
    }
}

@Suite struct SendingTests {
    private let raw = Data("Subject: Тест\r\n\r\n???>>>~~~\r\n".utf8)

    private struct Body: Decodable {
        struct Message: Decodable { var raw: String; var threadId: String? }
        var raw: String?
        var threadId: String?
        var message: Message?
    }
    private func body(_ request: URLRequest?) throws -> Body {
        try JSONDecoder().decode(Body.self, from: try #require(request?.httpBody))
    }

    @Test func sendEncodesRawAndThread() async throws {
        let (backend, transport) = try makeBackend { _ in .json(#"{"id":"sent-1","threadId":"t-1","labelIds":["SENT"]}"#) }
        #expect(try await backend.send(raw, replyingTo: RemoteThreadID("t-1")) == RemoteMessageID("sent-1"))
        _ = try await backend.send(raw, replyingTo: nil)
        #expect(transport.requests.map(\.call) == ["POST messages/send", "POST messages/send"])

        let reply = try body(transport.requests.first)
        #expect(reply.threadId == "t-1")
        let text = try #require(reply.raw)
        #expect(!text.contains { "+/=".contains($0) })
        #expect(Base64URL.decode(text) == raw)
        #expect(try body(transport.requests.last).threadId == nil)
    }

    @Test func sendIsNeverRepeatedBlindly() async throws {
        let (failing, transport) = try makeBackend { _ in .json(#"{"error":{"code":503,"message":"Backend Error"}}"#, status: 503) }
        await #expect(throws: BackendError.server(status: 503, message: "Backend Error")) {
            _ = try await failing.send(raw, replyingTo: nil)
        }
        #expect(transport.requests.count == 1)

        // Connection dropped mid-request: the message may have been sent; "no network": it definitely was not
        let (dropped, _) = try makeBackend { _ in throw URLError(.networkConnectionLost) }
        await #expect { _ = try await dropped.send(raw, replyingTo: nil) } throws: {
            if case BackendError.server(0, _) = $0 { true } else { false }
        }
        let (offline, _) = try makeBackend { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: BackendError.offline) { _ = try await offline.send(raw, replyingTo: nil) }
    }

    @Test func sendRetriesWhenRateLimited() async throws {
        let calls = Recorder<Int>()
        let (backend, _) = try makeBackend { _ in
            calls.append(1)
            return calls.count == 1 ? .json("{}", status: 429) : .json(#"{"id":"ok"}"#)
        }
        #expect(try await backend.send(raw, replyingTo: nil) == RemoteMessageID("ok"))
    }

    @Test func oversizedMessageIsRejectedLocally() async throws {
        let (backend, transport) = try makeBackend { _ in .init() }
        await #expect { _ = try await backend.send(Data(count: GmailBackend.maxMessageSize + 1), replyingTo: nil) } throws: {
            if case BackendError.server(413, _) = $0 { true } else { false }
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func largeMessageGoesThroughUpload() async throws {
        let (backend, transport) = try makeBackend { request in
            request.path.hasSuffix("send") ? .json(#"{"id":"s","threadId":"t-1"}"#)
                : .json(#"{"id":"r-1","message":{"id":"m1","threadId":"t-1"}}"#)
        }
        let large = Data("Subject: big\r\n\r\n".utf8) + Data(repeating: UInt8(ascii: "a"), count: GmailBackend.maxJSONMessageSize)
        _ = try await backend.send(large, replyingTo: RemoteThreadID("t-1"))
        _ = try await backend.saveDraft(large, replacing: nil, replyingTo: RemoteThreadID("t-1"))
        for (request, json) in zip(transport.requests, [#"{"threadId":"t-1"}"#, #"{"message":{"threadId":"t-1"}}"#]) {
            #expect(request.url?.absoluteString.hasPrefix("https://gmail.googleapis.com/upload/gmail/v1/users/me/") == true)
            #expect(request.query("uploadType") == ["multipart"])
            #expect(request.timeoutInterval == 600)
            let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
            let boundary = try #require(type.components(separatedBy: "boundary=").last)
            #expect(type.hasPrefix("multipart/related;"))
            let head = "--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n\(json)\r\n--\(boundary)\r\nContent-Type: message/rfc822\r\n\r\n"
            #expect(request.httpBody == Data(head.utf8) + large + Data("\r\n--\(boundary)--\r\n".utf8))
        }
    }

    @Test func sentMessageIsFoundByIDOrByOwnHeader() async throws {
        let (indexed, transport) = try makeBackend { _ in .json(#"{"messages":[{"id":"s1","threadId":"t"}]}"#) }
        #expect(try await indexed.findSent(rfcMessageID: "me@x") == RemoteMessageID("s1"))
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].query("q") == ["rfc822msgid:me@x"])
        #expect(transport.requests[0].query("labelIds") == ["SENT"])

        // The search found nothing, Gmail replaced the Message-ID with its own: recognize it by our header
        let (backend, _) = try makeBackend { request in
            if !request.query("q").isEmpty { return .json("{}") }
            if request.path.hasSuffix("/messages") { return .json(#"{"messages":[{"id":"a","threadId":"t"},{"id":"gone","threadId":"t"},{"id":"b","threadId":"t"}]}"#) }
            if request.path.hasSuffix("gone") { return notFoundReply }
            let own = request.path.hasSuffix("/b") ? "me@x" : "other@x"
            return .json(#"{"id":"x","payload":{"headers":[{"name":"Message-Id","value":"<CA+1@mail.gmail.com>"},{"name":"X-ZestMail-ID","value":"\#(own)"}]}}"#)
        }
        #expect(try await backend.findSent(rfcMessageID: "me@x") == RemoteMessageID("b"))
        #expect(try await backend.findSent(rfcMessageID: "missing@x") == nil)
    }

    @Test func deleteDraftUsesDraftIDAndForgivesMissing() async throws {
        let (backend, transport) = try makeBackend { request in
            switch request.httpMethod {
            case "GET": .json(#"{"drafts":[{"id":"r-1","message":{"id":"m1","threadId":"t"}}]}"#)
            default: transportReply(request)
            }
        }
        try await backend.deleteDraft(RemoteMessageID("m1"))
        try await backend.deleteDraft(RemoteMessageID("unknown"))
        #expect(transport.requests.map(\.call) == ["GET drafts", "DELETE drafts/r-1", "GET drafts"])
        try await backend.deleteDraft(RemoteMessageID("m1")) // already gone: 404
    }

    @Sendable private func transportReply(_ request: URLRequest) -> StubTransport.Reply { notFoundReply }

    @Test func draftCreateThenReplaceUsesDraftID() async throws {
        let (backend, transport) = try makeBackend { request in
            request.httpMethod == "POST" ? .json(#"{"id":"r-1","message":{"id":"m1","threadId":"t1","labelIds":["DRAFT"]}}"#)
                : .json(#"{"id":"r-1","message":{"id":"m2","threadId":"t1","labelIds":["DRAFT"]}}"#)
        }
        let first = try await backend.saveDraft(raw, replacing: nil)
        #expect(first == RemoteMessageID("m1"))
        #expect(try await backend.saveDraft(raw, replacing: first) == RemoteMessageID("m2"))
        // A repeat with the old id (the response was lost) hits the same draft
        _ = try await backend.saveDraft(raw, replacing: first)
        #expect(transport.requests.map(\.call) == ["POST drafts", "PUT drafts/r-1", "PUT drafts/r-1"])
        #expect(try body(transport.requests[0]).message?.threadId == nil)
        let update = try #require(try body(transport.requests[1]).message)
        #expect(Base64URL.decode(update.raw) == raw)
        #expect(update.threadId == "t1")
    }

    @Test func unknownDraftIsFoundThroughList() async throws {
        let (backend, transport) = try makeBackend { request in
            if request.httpMethod == "PUT" { return .json(#"{"id":"r-7","message":{"id":"new","threadId":"t7"}}"#) }
            return request.query("pageToken").isEmpty
                ? .json(#"{"drafts":[{"id":"r-1","message":{"id":"other","threadId":"t"}}],"nextPageToken":"2","resultSizeEstimate":2}"#)
                : .json(#"{"drafts":[{"id":"r-7","message":{"id":"m7","threadId":"t7"}}],"resultSizeEstimate":2}"#)
        }
        #expect(try await backend.saveDraft(raw, replacing: RemoteMessageID("m7")) == RemoteMessageID("new"))
        #expect(transport.requests.map(\.call) == ["GET drafts", "GET drafts", "PUT drafts/r-7"])
    }

    @Test func missingDraftIsCreatedAgain() async throws {
        let (backend, transport) = try makeBackend { request in
            switch request.httpMethod {
            case "GET": .json(#"{"drafts":[{"id":"r-1","message":{"id":"m1","threadId":"t"}}]}"#)
            case "PUT": notFoundReply
            default: .json(#"{"id":"r-2","message":{"id":"m2","threadId":"t2"}}"#)
            }
        }
        // Not in the list
        #expect(try await backend.saveDraft(raw, replacing: RemoteMessageID("zzz")) == RemoteMessageID("m2"))
        #expect(transport.requests.map(\.call) == ["GET drafts", "POST drafts"])
        // Disappeared between the lookup and the write
        #expect(try await backend.saveDraft(raw, replacing: RemoteMessageID("m1")) == RemoteMessageID("m2"))
        #expect(transport.requests.map(\.call).suffix(3) == ["GET drafts", "PUT drafts/r-1", "POST drafts"])
    }
}

@Suite struct SearchTests {
    @Test(arguments: [
        ("invoice acme", "invoice acme"),
        ("  договор\n №42 ", "договор №42"),
        (#""exact phrase" rest"#, #""exact phrase" rest"#),
        ("«точная фраза»", #""точная фраза""#),
        ("from:bob", #""from:bob""#),
        ("-secret +more follow-up", #""-secret" "+more" follow-up"#),
        ("this OR that or", #"this "OR" that or"#),
        ("{a} (b)", #""{a}" "(b)""#),
        (#"unclosed "two words"#, #"unclosed "two words""#),
        ("bob@example.com", "bob@example.com"),
        (#" "" - ( "#, ""),
    ])
    func translation(text: String, expected: String) {
        #expect(GmailSearchQuery.translate(text) == expected)
    }

    @Test func participants() {
        func q(_ text: String, _ email: String, _ role: ParticipantRole = .with) -> String {
            GmailSearchQuery.translate(RemoteQuery(text: text, participant: .init(email: email, role: role)))
        }
        #expect(q("договор", "ann@example.com") == "{from:ann@example.com to:ann@example.com cc:ann@example.com} договор")
        #expect(q("", " ann@example.com ", .from) == "from:ann@example.com")
        #expect(q("", "ann@example.com", .to) == "to:ann@example.com")
        #expect(q("", "ann@example.com", .cc) == "cc:ann@example.com")
        // An address cannot add conditions to the query.
        #expect(!q("", "a@b.co} OR in:trash", .from).hasPrefix("from:"))
        #expect(q("", "a{b@example.com", .from) == #""a{b@example.com""#)
    }

    @Test func conditions() {
        func q(_ test: SearchCondition.Test, not isNegated: Bool = false) -> String {
            GmailSearchQuery.translate(RemoteQuery(text: "", conditions: [.init(test, isNegated: isNegated)]))
        }
        let from = Date(timeIntervalSince1970: 1_700_000_000), until = Date(timeIntervalSince1970: 1_700_086_400)
        #expect(q(.person(["ann"], .from)) == "from:ann")
        #expect(q(.person(["Ann Lee", "@example.com"], .from)) == #"{from:"Ann Lee" from:@example.com}"#)
        #expect(q(.person(["ann"], .with)) == "{from:ann to:ann cc:ann}")
        #expect(q(.person(["ann", "bob"], .to), not: true) == "-to:ann -to:bob")
        #expect(q(.subject("spring invoice")) == #"subject:"spring invoice""#)
        #expect(q(.text("spring invoice"), not: true) == #"-"spring invoice""#)
        #expect(q(.text("draft"), not: true) == "-draft")
        #expect(q(.filename("pdf")) == "filename:pdf")
        #expect(q(.hasAttachment) == "has:attachment" && q(.hasAttachment, not: true) == "-has:attachment")
        #expect(q(.local(.vip)) == "" && q(.local(.mailingList), not: true) == "")
        #expect(q(.isUnread) == "is:unread" && q(.isUnread, not: true) == "is:read")
        #expect(q(.isFlagged) == "is:starred" && q(.isFlagged, not: true) == "-is:starred")
        #expect(q(.date(from: from, until: nil)) == "after:1699999999")
        #expect(q(.date(from: from, until: until)) == "after:1699999999 before:1700086401")
        #expect(q(.date(from: from, until: until), not: true) == "{before:1700000001 after:1700086399}")
        // A value cannot add conditions of its own.
        #expect(q(.subject(#"a" OR in:trash {b"#)) == #"subject:"a OR in trash b""#)
        #expect(q(.subject("OR")) == #"subject:"OR""#)
        #expect(q(.subject("()")) == "")
        #expect(GmailSearchQuery.translate(RemoteQuery(text: "invoice", participant: .init(email: "ann@example.com", role: .from), conditions: [.init(.isUnread)],
                                                       excludedMailboxes: [.init("INBOX"), .init("Label_1")]))
            == "from:ann@example.com invoice is:unread -in:inbox")
    }

    @Test func requiredLabels() async throws {
        let (backend, transport) = try makeBackend { _ in .json(#"{"resultSizeEstimate":0}"#) }
        _ = try await backend.search(RemoteQuery(text: "", mailboxes: [.init("INBOX"), .init("Label_1")]), page: nil)
        _ = try await backend.search(RemoteQuery(text: "x", mailbox: .init("INBOX"), mailboxes: [.init("TRASH"), .init("INBOX")]), page: nil)
        #expect(transport.requests.map { $0.query("labelIds") } == [["INBOX", "Label_1"], ["INBOX", "TRASH"]])
        #expect(transport.requests.map { $0.query("q") } == [[], ["x"]])
        #expect(transport.requests.map { $0.query("includeSpamTrash") } == [[], ["true"]])
    }

    @Test func threadRequest() async throws {
        let (backend, transport) = try makeBackend { request in
            request.path.hasSuffix("/threads/t1") ? .json(#"{"messages":[{"id":"a","threadId":"t1"},{"id":"b","threadId":"t1"}]}"#) : notFoundReply
        }
        #expect(try await backend.messages(inThread: RemoteThreadID("t1")) == ids("a", "b"))
        #expect(transport.requests.first?.query("format") == ["minimal"])
        await #expect(throws: BackendError.notFound) { _ = try await backend.messages(inThread: RemoteThreadID("gone")) }
    }

    @Test func searchRequestAndHeaders() async throws {
        let (backend, transport) = try makeBackend { request in
            request.path.hasSuffix("/messages")
                ? .json(#"{"messages":[{"id":"b","threadId":"t"},{"id":"gone","threadId":"t"},{"id":"a","threadId":"t"}],"nextPageToken":"n2"}"#)
                : request.path.contains("gone") ? notFoundReply
                : .json(Fixture.shortMessage(id: String(request.path.split(separator: "/").last!)))
        }
        let page = try await backend.search(RemoteQuery(text: "is:unread счёт&q=1", mailbox: RemoteMailboxID("Label_1")),
                                            page: PageToken("n1"))
        #expect(page.ids == ids("b", "gone", "a"))
        #expect(transport.requests.count == 1) // search does not request headers
        #expect(try await backend.fetchHeaders(page.ids).map(\.id) == ids("b", "a"))
        #expect(page.nextToken == PageToken("n2"))
        let list = try #require(transport.requests.first)
        #expect(list.query("q") == [#""is:unread" счёт&q=1"#])
        #expect(list.query("labelIds") == ["Label_1"])
        #expect(list.query("pageToken") == ["n1"])
        #expect(list.query("maxResults") == ["25"])
    }

    @Test func mailboxFilters() async throws {
        let (backend, transport) = try makeBackend { _ in .json(#"{"resultSizeEstimate":0}"#) }
        for mailbox in [nil, "ZEST_ALL_MAIL", "TRASH"] {
            _ = try await backend.search(RemoteQuery(text: "x", mailbox: mailbox.map { RemoteMailboxID($0) }), page: nil)
        }
        #expect(transport.requests.map { $0.query("labelIds") } == [[], [], ["TRASH"]])
        #expect(transport.requests.map { $0.query("includeSpamTrash") } == [[], [], ["true"]])
        #expect(try await backend.search(RemoteQuery(text: "  "), page: nil).ids.isEmpty)
        #expect(transport.requests.count == 3) // an empty query is not sent
    }

    @Test func errorsAreMapped() async throws {
        let (backend, _) = try makeBackend { _ in throw URLError(.timedOut) }
        await #expect(throws: BackendError.offline) { _ = try await backend.search(RemoteQuery(text: "x"), page: nil) }
    }
}
