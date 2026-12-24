import Foundation
import Testing
import ZestCore
@testable import ZestGmail

@Suite struct LabelTests {
    private static let list = """
    {"labels":[{"id":"INBOX","name":"INBOX","type":"system"},{"id":"Label_1","name":"Work","type":"user"},
    {"id":"Label_2","name":"Work/Old","type":"user"},{"id":"Label_3","name":"Workshop","type":"user"}]}
    """

    private func backend() throws -> (GmailBackend, StubTransport) {
        try makeBackend { request in
            request.httpMethod == "GET" ? .json(Self.list) : request.httpMethod == "DELETE" ? .init(status: 204)
                : .json(#"{"id":"Label_9","name":"New","type":"user"}"#)
        }
    }

    @Test func createInsideAnother() async throws {
        let (backend, transport) = try backend()
        #expect(try await backend.createMailbox(named: "New", in: RemoteMailboxID("Label_1")) == RemoteMailboxID("Label_9"))
        #expect(transport.requests.map(\.call) == ["GET labels", "POST labels"])
        #expect(transport.requests.last?.bodyText == #"{"labelListVisibility":"labelShow","messageListVisibility":"show","name":"Work/New"}"#)
    }

    /// Gmail does not rename nested labels itself.
    @Test func renameTakesNestedAlong() async throws {
        let (backend, transport) = try backend()
        #expect(try await backend.renameMailbox(RemoteMailboxID("Label_1"), named: "Job").isEmpty)
        #expect(transport.requests.map(\.call) == ["GET labels", "PATCH labels/Label_1", "PATCH labels/Label_2"])
        #expect(transport.requests.dropFirst().map(\.bodyText) == [#"{"name":"Job"}"#, #"{"name":"Job/Old"}"#])
        try await backend.renameMailbox(RemoteMailboxID("Label_2"), named: "New")
        #expect(transport.requests.last?.bodyText == #"{"name":"Work/New"}"#)
    }

    @Test func deleteTakesNestedAlong() async throws {
        let (backend, transport) = try backend()
        try await backend.deleteMailbox(RemoteMailboxID("Label_1"))
        #expect(transport.requests.map(\.call) == ["GET labels", "DELETE labels/Label_2", "DELETE labels/Label_1"])
        try await backend.deleteMailbox(RemoteMailboxID("Label_77"))
        #expect(transport.requests.count == 4)
        await #expect { try await backend.deleteMailbox(RemoteMailboxID("INBOX")) } throws: {
            if case BackendError.server(400, _) = $0 { true } else { false }
        }
    }
}
