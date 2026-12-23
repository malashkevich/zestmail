import Foundation
import Synchronization
import Testing
import ZestCore
@testable import ZestSearch


private func folder(_ name: String, _ role: MailboxRole? = nil) -> RemoteMailbox {
    RemoteMailbox(id: RemoteMailboxID(name), name: name, kind: .folders, role: role)
}

private func row(_ folder: String, _ id: String, _ version: String? = nil) -> SearchableMessage {
    SearchableMessage(id: rowID(folder, version, id), mailboxIDs: [RemoteMailboxID(folder)], mailboxVersion: version,
                      from: [EmailAddress(email: "test@example.org")], subject: "Report", date: date("2026-01-01"))
}

@Suite("mail search scope") struct SearchScopeTests {
    let folders = [
        folder("Custom"), folder("Bin", .trash), folder("Old", .archive), folder("Out", .sent),
        folder("Bad", .junk), folder("In", .inbox), folder("Out", .sent), folder("Current"),
    ]
    private func paths(_ current: String, wholeAccount: Bool, in folders: [RemoteMailbox]? = nil) -> [String] {
        searchMailboxes(folders ?? self.folders, current: RemoteMailboxID(current), wholeAccount: wholeAccount).map(\.rawValue)
    }

    @Test("uses the special All Mail folder even when localized and recognizes older Gmail caches")
    func allMail() {
        let localized = folder("[Gmail]/Alle Nachrichten", .all)
        #expect(allMailMailbox(in: folders + [localized]) == localized)
        #expect(allMailMailbox(in: [folder("[Gmail]/All Mail")])?.name == "[Gmail]/All Mail")
        #expect(allMailMailbox(in: folders + [folder("All Mail", .archive)]) == nil)
    }

    @Test("searches current, inbox, sent, archive then remaining folders once without junk or trash")
    func order() {
        #expect(paths("Current", wholeAccount: true) == ["Current", "In", "Out", "Old", "Custom"])
        #expect(paths("Bin", wholeAccount: true) == ["In", "Out", "Old", "Custom", "Current"])
    }

    @Test("allows explicitly searching trash and falls back to the current path before folders arrive")
    func currentOnly() {
        #expect(paths("Bin", wholeAccount: false) == ["Bin"])
        #expect(paths("In", wholeAccount: true, in: []) == ["In"])
    }
}

@Suite("mail page identity") struct PageIdentityTests {
    @Test("updates overlapping results but preserves the same UID from another folder")
    func overlap() {
        let inbox = row("In", "1"), sent = row("Sent", "1")
        var newer = inbox
        newer.isFlagged = true
        #expect(mergeMessages([inbox, sent], with: [newer, newer]) == [newer, sent])
        #expect(inbox.id != sent.id)
    }

    @Test("invalidates an entire previous folder version without touching other folders")
    func versions() {
        let old = row("In", "1", "101"), fresh = row("In", "1", "102"), sent = row("Sent", "1", "101")
        #expect(old.id != fresh.id)
        #expect(mergeMessages([old, row("In", "2", "101"), row("In", "3"), sent], with: [fresh]) == [sent, fresh])
    }
}

@Suite("mail page requests") struct PageRequestTests {
    let requests = [
        SearchPageRequest(mailbox: RemoteMailboxID("In"), before: PageToken("10")),
        SearchPageRequest(mailbox: RemoteMailboxID("Out"), before: PageToken("9")),
        SearchPageRequest(mailbox: RemoteMailboxID("Old")),
    ]

    @Test("runs at most two workers, reports partial failure and preserves empty pages with cursors")
    func partialFailure() async {
        let load = Mutex((active: 0, peak: 0))
        var pages: [SearchPageRequest: String?] = [:]
        var calls = 0
        await fetchSearchPages(requests, fetch: { request in
            load.withLock { $0.active += 1; $0.peak = max($0.peak, $0.active) }
            try? await Task.sleep(for: .milliseconds(20))
            load.withLock { $0.active -= 1 }
            if request.mailbox.rawValue == "Out" { throw BackendError.offline }
            return request.mailbox.rawValue == "In" ? "cursor 5" : "empty"
        }, onPage: { request, page in calls += 1; pages[request] = .some(page) })
        #expect(load.withLock(\.peak) == 2)
        #expect(calls == 3)
        #expect(pages == [requests[0]: "cursor 5", requests[1]: String?.none, requests[2]: "empty"])
    }

    @Test("discards late successes and failures after cancellation and skips queued work")
    func cancellation() async {
        let requests = requests
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let fetched = Mutex(0), reported = Mutex(0)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await fetchSearchPages(requests, fetch: { request in
                    fetched.withLock { $0 += 1 }
                    signal.yield()
                    // Wait for the cancellation but don't throw it: a late success must be lost too.
                    while !Task.isCancelled { await Task.yield() }
                    if request.mailbox.rawValue == "In" { throw BackendError.offline }
                    return "late"
                }, onPage: { _, _ in reported.withLock { $0 += 1 } })
            }
            var iterator = started.makeAsyncIterator()
            await iterator.next()
            await iterator.next()
            group.cancelAll()
        }
        #expect(fetched.withLock { $0 } == 2)
        #expect(reported.withLock { $0 } == 0)
    }

    @Test("does not start an already cancelled search")
    func alreadyCancelled() async {
        let requests = requests
        let fetched = Mutex(0)
        await withTaskGroup(of: Void.self) { group in
            group.cancelAll()
            group.addTask {
                await fetchSearchPages(requests, fetch: { _ in fetched.withLock { $0 += 1 } }, onPage: { _, _ in })
            }
        }
        #expect(fetched.withLock { $0 } == 0)
    }
}
