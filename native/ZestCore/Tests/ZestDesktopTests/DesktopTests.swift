import Foundation
import Testing
import ZestCore
import ZestEngine
@testable import ZestStore
@testable import ZestDesktop

private let modes: [ContainerKind] = [.labels, .folders]
private let account = AccountID(rawValue: 7)

private func row(_ id: Int64, from: EmailAddress? = EmailAddress(name: "Ann", email: "ann@example.com"), subject: String = "Hello",
                 thread: Int64? = nil) -> MessageRow {
    MessageRow(id: MessageID(rawValue: id), from: from.map { [$0] } ?? [], to: [], subject: subject, preview: "Preview \(id)",
               date: Date(timeIntervalSince1970: Double(id)), isRead: false, isFlagged: false, isAnswered: false, isDraft: false,
               hasAttachments: false, threadID: thread.map(ThreadID.init(rawValue:)), threadMessageCount: 1)
}

@Suite struct NotificationContent {
    @Test func identifiersSurviveARoundTrip() {
        for target in [NotificationTarget.message(account, MessageID(rawValue: 42)), .inbox(account), .event(account, "42:1766480400000"),
                       .event(account, "42:-3600000")] {
            #expect(NotificationTarget(identifier: target.identifier) == target)
        }
        for text in ["", "message", "message-7", "message-7-x", "message-7-1-2", "inbox-", "other-7-1", "event-7", "event-7-42", "event-x-42:1", "event-7-42:x", "event-7-42:1:2"] {
            #expect(NotificationTarget(identifier: text) == nil, "\(text)")
        }
    }

    @Test func oneNotificationPerMessage() {
        let made = MailNotification.make(for: [row(1, thread: 3), row(2, from: EmailAddress(email: "bob@example.com"), subject: "")], account: account)
        #expect(made.map(\.title) == ["Ann", "bob@example.com"])
        #expect(made.map(\.subtitle) == ["Hello", "(No Subject)"])
        #expect(made.map(\.body) == ["Preview 1", "Preview 2"])
        #expect(made.map(\.target) == [.message(account, MessageID(rawValue: 1)), .message(account, MessageID(rawValue: 2))])
        #expect(made[0].group == "thread-7-3" && made.allSatisfy(\.hasActions))
        #expect(MailNotification.make(for: [], account: account).isEmpty)
    }

    @Test func manyMessagesComeAsASummary() {
        let names = ["Ann", "Bob", "Ann", "Cid", "Dan", "Eve"]
        let rows = names.enumerated().map { row(Int64($0.offset), from: EmailAddress(name: $0.element, email: "x@example.com")) }
        #expect(MailNotification.make(for: Array(rows.prefix(5)), account: account).count == 5)
        let made = MailNotification.make(for: rows, account: account)
        #expect(made.count == 1 && made[0].target == .inbox(account) && !made[0].hasActions)
        #expect(made[0].title == "6 New Messages" && made[0].body == "Eve, Dan, Cid and 2 more")
    }

    @Test func badge() {
        #expect(DockBadge.text(unread: 0) == nil && DockBadge.text(unread: -1) == nil)
        #expect(DockBadge.text(unread: 12) == "12")
    }
}

/// The whole path: the server, the engine, the database, the notification.
@MainActor @Suite struct Notifying {
    @MainActor private struct Desk {
        let backend: FakeBackend, store: Store, engine: SyncEngine, account: AccountID
        let center: FakeNotificationCenter
        let notifier: MailNotifier

        init(_ mode: ContainerKind, email: String = "me@example.com", sharing other: Desk? = nil) async throws {
            let owner = EmailAddress(email: email)
            backend = FakeBackend(mode: mode, dataset: FakeDataset(owner: owner, userMailboxes: [], messages: [
                FakeMessage(key: 1, from: EmailAddress(email: "ann@example.com"), to: [owner], subject: "Old", text: "", date: Date(), isRead: false),
            ]))
            store = try other?.store ?? Store.inMemory()
            account = try await store.openAccount(kind: "fake", email: owner.email)
            var configuration = EngineConfiguration()
            configuration.prefetchCount = 0
            configuration.mailboxRefreshInterval = .zero
            engine = try await SyncEngine(store: store, account: account, backend: backend, configuration: configuration)
            center = other?.center ?? FakeNotificationCenter()
            notifier = MailNotifier(store: store, account: account, center: center)
            notifier.start(newMail: engine.newMail())
            try await engine.refresh()
        }

        func receive(_ subject: String) async throws -> MessageID {
            try await backend.deliver(subject: subject, date: Date())
            try await engine.refresh()
            try await Notifying.eventually { center.posted.contains { $0.subtitle == subject } }
            guard case let .message(_, id) = center.posted.last(where: { $0.subtitle == subject })?.target else { throw Missing() }
            return id
        }
    }
    private struct Missing: Error {}

    private static func eventually(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<1000 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw Missing()
    }

    @Test(arguments: modes) func newMailIsShownOnce(mode: ContainerKind) async throws {
        let desk = try await Desk(mode)
        _ = try await desk.receive("Fresh")
        try await desk.engine.refresh()
        _ = try await desk.receive("Next")
        #expect(desk.center.posted.map(\.subtitle) == ["Fresh", "Next"])
        #expect(desk.center.permissionRequests == 1)
    }

    @Test(arguments: modes) func handledMailIsWithdrawn(mode: ContainerKind) async throws {
        let desk = try await Desk(mode)
        let read = try await desk.receive("Read here"), archived = try await desk.receive("Archived here")
        _ = try await desk.receive("Read on the phone")
        _ = try await desk.receive("Stays")
        // A notification of another account is none of our business.
        let foreign = MailNotification(target: .message(AccountID(rawValue: 999), read), title: "", subtitle: "Foreign", body: "", group: "")
        await desk.center.post(foreign)
        try await desk.engine.perform(.setRead([read], true))
        try await desk.engine.perform(.archive([archived]))
        let remote = try #require(await desk.backend.headersByMailbox().values.joined().first { $0.subject == "Read on the phone" })
        try await desk.backend.remoteSetRead(remote.id, true)
        try await desk.engine.refresh()
        try await Self.eventually { desk.center.visible.map(\.subtitle) == ["Stays", "Foreign"] }
    }

    /// What the settings leave out is never shown, and does not come later either.
    @Test func onlySelectedMailIsAnnounced() async throws {
        let desk = try await Desk(.labels)
        desk.notifier.select = { $0.filter { $0.subject.hasPrefix("Wanted") } }
        try await desk.backend.deliver(subject: "Other", date: Date())
        try await desk.engine.refresh()
        _ = try await desk.receive("Wanted")
        desk.notifier.select = { $0 }
        _ = try await desk.receive("Anything")
        #expect(desk.center.posted.map(\.subtitle) == ["Wanted", "Anything"])
    }

    @Test(arguments: modes) func summaryOfManyMessages(mode: ContainerKind) async throws {
        let desk = try await Desk(mode)
        for number in 1...8 { try await desk.backend.deliver(subject: "Batch \(number)", date: Date()) }
        try await desk.engine.refresh()
        try await Self.eventually { !desk.center.visible.isEmpty }
        #expect(desk.center.visible.map(\.title) == ["8 New Messages"])
        desk.notifier.removeSummary()
        #expect(desk.center.visible.isEmpty)
    }

    /// Two mailboxes share the database and Notification Center.
    @Test(arguments: modes) func mailboxesDoNotTouchEachOther(mode: ContainerKind) async throws {
        let first = try await Desk(mode), second = try await Desk(mode, email: "second@example.com", sharing: first)
        let center = first.center
        let read = try await first.receive("First")
        let kept = try await second.receive("Second")
        #expect(center.posted.map(\.target) == [.message(first.account, read), .message(second.account, kept)])
        try await first.engine.perform(.setRead([read], true))
        try await Self.eventually { center.visible.map(\.subtitle) == ["Second"] }

        for desk in [first, second] {
            for number in 1...6 { try await desk.backend.deliver(subject: "Batch \(number)", date: Date()) }
            try await desk.engine.refresh()
        }
        try await Self.eventually { center.visible.count == 3 }
        first.notifier.removeSummary()
        #expect(center.visible.map(\.target) == [.message(second.account, kept), .inbox(second.account)])

        // Signing out of the first mailbox.
        _ = try await first.receive("Last")
        first.notifier.stop()
        await first.notifier.removeAll()
        #expect(center.visible.map(\.target) == [.message(second.account, kept), .inbox(second.account)])
        try await first.store.removeAccount(first.account)
        _ = try await second.receive("After")
        #expect(center.visible.map(\.target.account) == [second.account, second.account, second.account])
    }

    @Test func stoppedNotifierIsSilent() async throws {
        let desk = try await Desk(.labels)
        _ = try await desk.receive("Before")
        desk.notifier.stop()
        try await desk.backend.deliver(subject: "After", date: Date())
        try await desk.engine.refresh()
        try await Task.sleep(for: .milliseconds(100))
        #expect(desk.center.visible.map(\.subtitle) == ["Before"])
    }
}

@MainActor @Suite struct LoginItemTests {
    private struct Refused: LocalizedError { var errorDescription: String? { "Operation not permitted" } }

    @Test func offUntilTheUserTurnsItOn() {
        let service = FakeLoginItemService(), item = LoginItem(service: service)
        #expect(!item.isOn)
        item.setOn(true)
        #expect(item.isOn && service.status == .on && item.error == nil)
        item.setOn(false)
        #expect(!item.isOn && service.status == .off)
    }

    @Test func approvalIsNotAnError() {
        let service = FakeLoginItemService(), item = LoginItem(service: service)
        service.statusAfterRegistering = .needsApproval
        service.failure = Refused()
        item.setOn(true)
        #expect(item.status == .needsApproval && item.isOn && item.error == nil)
    }

    @Test func failureIsReportedAndTheSwitchGoesBack() {
        let service = FakeLoginItemService(), item = LoginItem(service: service)
        service.statusAfterRegistering = .off
        service.failure = Refused()
        item.setOn(true)
        #expect(!item.isOn && item.error == "Operation not permitted")
        service.failure = nil
        service.statusAfterRegistering = .on
        item.setOn(true)
        #expect(item.isOn && item.error == nil)
    }

    @Test func followsSystemSettings() {
        let service = FakeLoginItemService(), item = LoginItem(service: service)
        service.status = .on
        item.refresh()
        #expect(item.isOn)
    }
}
