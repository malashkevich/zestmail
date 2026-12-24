import Foundation
import Testing
import ZestCore
@testable import ZestGmail

/// The shapes of https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.settings.filters. Never run
/// against the real service.
struct FilterTests {
    private let sender = SenderKey(rawValue: "offers@spam.example")!
    private let made = #"{"id":"ANe1","criteria":{"from":"offers@spam.example"},"action":{"addLabelIds":["TRASH"]}}"#

    @Test func blockingMakesAFilter() async throws {
        let made = made
        let (backend, transport) = try makeBackend { $0.httpMethod == "POST" ? .json(made) : .json("{}") }
        #expect(try await backend.block(sender, to: .trash) == RemoteFilterID("ANe1"))
        #expect(transport.requests.map(\.call) == ["GET settings/filters", "POST settings/filters"])
        #expect(transport.requests[1].bodyText == #"{"action":{"addLabelIds":["TRASH"]},"criteria":{"from":"offers@spam.example"}}"#)
        _ = try await backend.block(sender, to: .junk)
        #expect(transport.requests[3].bodyText == #"{"action":{"removeLabelIds":["INBOX"]},"criteria":{"from":"offers@spam.example"}}"#)
    }

    @Test func aFilterThatIsThereIsUsed() async throws {
        let narrower = #"{"id":"other","criteria":{"from":"offers@spam.example","subject":"Sale"},"action":{"addLabelIds":["TRASH"]}}"#
        let (backend, transport) = try makeBackend { [made] _ in .json(#"{"filter":[\#(narrower),\#(made)]}"#) }
        #expect(try await backend.block(sender, to: .trash) == RemoteFilterID("ANe1"))
        #expect(transport.requests.count == 1)
    }

    @Test func domainsAreLeftToTheApp() async throws {
        let (backend, transport) = try makeBackend { _ in .json("{}") }
        let domain = SenderKey(rawValue: "@spam.example")!
        #expect(backend.canBlock(sender) && !backend.canBlock(domain))
        await #expect(throws: BackendError.self) { try await backend.block(domain, to: .trash) }
        #expect(transport.requests.isEmpty)
    }

    @Test func removing() async throws {
        let (backend, transport) = try makeBackend { _ in .init(status: 204) }
        try await backend.removeFilter(RemoteFilterID("ANe1"))
        #expect(transport.requests.map(\.call) == ["DELETE settings/filters/ANe1"])
        let (gone, _) = try makeBackend { _ in notFoundReply }
        try await gone.removeFilter(RemoteFilterID("ANe1"))
    }

    @Test func withoutTheScope() async throws {
        let refusal = #"{"error":{"code":403,"message":"Request had insufficient authentication scopes.","errors":[{"message":"Insufficient Permission","domain":"global","reason":"insufficientPermissions"}],"status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}"#
        let (backend, _) = try makeBackend { _ in .json(refusal, status: 403) }
        await #expect(throws: FilterError.accessNotGranted) { try await backend.block(sender, to: .trash) }
    }
}
