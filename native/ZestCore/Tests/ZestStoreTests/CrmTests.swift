import Testing
@testable import ZestStore

struct CrmTests {
    @Test func loggedMessagesAreRememberedPerAccount() async throws {
        let store = try Store.inMemory()
        let a = try await store.openAccount(kind: "test", email: "a@example.com"), b = try await store.openAccount(kind: "test", email: "b@example.com")
        try await store.setCrmRecord("1", for: "m@x", account: a)
        try await store.setCrmRecord("2", for: "m@x", account: a)
        #expect(try await store.crmRecord(for: "m@x", account: a) == "2")
        #expect(try await store.crmRecord(for: "m@x", account: b) == nil)
        try await store.setCrmRecord(nil, for: "m@x", account: a)
        #expect(try await store.crmRecord(for: "m@x", account: a) == nil)
        try await store.setCrmRecord("3", for: "m@x", account: a)
        try await store.removeAccount(a)
        #expect(try await store.crmRecord(for: "m@x", account: a) == nil)
    }
}
