import Foundation
import Testing
import ZestCore
@testable import ZestImap

@Suite struct FolderTests {
    @Test func createRenameDelete() async throws {
        let mailbox = try await Mailbox { $0.addFolder("Work/Old") }, backend = mailbox.backend
        #expect(backend.capabilities.managesMailboxes && !backend.capabilities.keepsMailOfDeletedMailbox)
        let new = try await backend.createMailbox(named: "Проекты & Co", in: RemoteMailboxID("Work"))
        #expect(new.rawValue.hasPrefix("Work/&") && new.rawValue.hasSuffix(" &- Co"))
        #expect(try await backend.listMailboxes().first { $0.id == new }?.name == "Проекты & Co")

        let renamed = try await backend.renameMailbox(RemoteMailboxID("Work"), named: "Job")
        #expect(renamed[RemoteMailboxID("Work")] == RemoteMailboxID("Job") && renamed[RemoteMailboxID("Work/Old")] == RemoteMailboxID("Job/Old"))
        #expect(renamed.count == 3)
        #expect(try await backend.renameMailbox(RemoteMailboxID("Job"), named: "Job").isEmpty)
        #expect(try await backend.page(of: RemoteMailboxID("Job/Old"), before: nil, limit: 5).headers.isEmpty)

        // The fake server refuses to delete a folder with folders in it.
        try await backend.deleteMailbox(RemoteMailboxID("Job"))
        #expect(try await backend.listMailboxes().allSatisfy { !$0.id.rawValue.hasPrefix("Job") })
        // Already gone
        try await backend.deleteMailbox(RemoteMailboxID("Job"))
    }

    @Test func refusals() async throws {
        let mailbox = try await Mailbox(), backend = mailbox.backend
        defer { _ = mailbox }
        for body in [{ _ = try await backend.renameMailbox(RemoteMailboxID("INBOX"), named: "Mine") },
                     { try await backend.deleteMailbox(RemoteMailboxID("Trash")) },
                     { _ = try await backend.createMailbox(named: "a/b", in: nil) }] as [@Sendable () async throws -> Void] {
            await #expect { try await body() } throws: { if case BackendError.server(400, _) = $0 { true } else { false } }
        }
        await #expect(throws: BackendError.notFound) { _ = try await backend.renameMailbox(RemoteMailboxID("Nowhere"), named: "X") }
    }

    @Test(arguments: ["Plain", "A&B", "Архив", "日本 2026", "Räume", "😀 ok"]) func namesSurviveTheWire(_ name: String) {
        let wire = ModifiedUTF7.encode(name)
        #expect(wire.allSatisfy(\.isASCII) && ModifiedUTF7.decode(wire) == name)
    }
}
