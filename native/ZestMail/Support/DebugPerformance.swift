/// How many times the interface did its work again, for `-debug-perf`. Costs nothing in a release build.
@MainActor
enum PerfCount {
    enum Kind: Int, CaseIterable { case listChange, listMotion, listBody, rowBody, readerBody, toolbarBody, cardBody, pageBody, headerBody }

    #if DEBUG
    private static var counts = [Int](repeating: 0, count: Kind.allCases.count)
    static var text: String {
        func count(_ kind: Kind) -> Int { counts[kind.rawValue] }
        return "counts: list changed=\(count(.listChange)) (with motion \(count(.listMotion))), list body=\(count(.listBody)), "
            + "row bodies=\(count(.rowBody)), reader=\(count(.readerBody)), toolbar=\(count(.toolbarBody)), cards=\(count(.cardBody)), "
            + "pages=\(count(.pageBody)), headers=\(count(.headerBody))"
    }
    static func reset() { counts = [Int](repeating: 0, count: Kind.allCases.count) }
    #endif

    @inline(__always) static func note(_ kind: Kind) {
        #if DEBUG
        counts[kind.rawValue] += 1
        #endif
    }
}

#if DEBUG
import AppKit
import SwiftUI
import ZestCore
import ZestStore

// `-debug-perf`: how long the usual things take in a mailbox of a real size, and for how long each of them holds the main
// thread. Meant for the demo with `-fake -fake-large 3000`, in a build with optimization: a debug build is several times slower
// and says little. The lines start with `PERF`.

extension FakeDataset {
    /// The same mailbox with `count` more messages in Inbox: people, mailing lists with long HTML, conversations.
    func enlarged(by count: Int, now: Date = Date()) -> FakeDataset {
        var result = self
        let people = (0..<40).map { EmailAddress(name: "Person \($0) Example", email: "person\($0)@people\($0 % 7).example") }
        let lists = (0..<15).map { EmailAddress(name: "Weekly Digest \($0)", email: "news@list\($0).example") }
        let block = String(repeating: """
            <tr><td style="padding:12px 24px;font-family:Helvetica,Arial,sans-serif;font-size:14px;line-height:21px;color:#333">\
            <h2 style="margin:0 0 8px;font-size:18px">A headline of the digest</h2>\
            <p style="margin:0 0 8px">Some text of an ordinary mailing list, long enough to wrap over a few lines in the reader, \
            with a <a href="https://example.com/read?id=1">link to the article</a> and a picture.</p>\
            <img src="https://example.com/picture.png" width="552" height="120" alt="Picture"></td></tr>
            """, count: 40)
        let html = "<html><body><table width=\"600\" align=\"center\" cellpadding=\"0\" cellspacing=\"0\">\(block)</table></body></html>"
        let text = String(repeating: "Following up on what we discussed. The numbers look fine, the dates need one more look.\n\n", count: 8)
        var previous: Int?
        for index in 0..<count {
            let key = 100_000 + index
            let date = now.addingTimeInterval(TimeInterval(-(3 * 3600 + index * 17 * 60)))
            if index % 3 == 0 {
                let list = lists[index % lists.count]
                result.messages.append(FakeMessage(
                    key: key, from: list, to: [owner], subject: "Digest \(index): what happened this week", text: "The digest in plain text.",
                    html: html, date: date, isRead: index % 4 != 0,
                    headerLines: FakeMessage.listHeader(id: "list\(index % lists.count).example", links: ["https://list.example/u"], oneClick: true)))
                previous = nil
            } else {
                // Every other personal message answers the one before it: conversations of a few messages.
                let parent = index % 2 == 0 ? previous : nil
                result.messages.append(FakeMessage(
                    key: key, from: people[index % people.count], to: [owner], subject: parent == nil ? "Topic \(index): plans and dates" : "Re: plans and dates",
                    text: text, date: date, isRead: index % 5 != 0, replyTo: parent))
                previous = key
            }
        }
        return result
    }
}

/// Measures for how long the main thread does not answer. A block is sent to it every two milliseconds; how late it runs is how
/// long something else was holding the thread.
private final class StallMonitor: @unchecked Sendable {
    struct Stats {
        var worst = 0.0, blocked = 0.0
        var over16 = 0, over50 = 0, over100 = 0
        var text: String {
            String(format: "worst=%.0fms blocked=%.0fms stalls(>16/50/100)=%d/%d/%d", worst, blocked, over16, over50, over100)
        }
    }

    private let lock = NSLock()
    private var isPending = false
    private var stats = Stats()
    private let timer: DispatchSourceTimer

    init() {
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.zestmail.perf", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in self?.ping() }
        timer.resume()
    }

    private func ping() {
        lock.lock()
        let busy = isPending
        isPending = true
        lock.unlock()
        guard !busy else { return }
        let sent = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async {
            let late = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000
            self.lock.lock()
            self.isPending = false
            self.stats.worst = max(self.stats.worst, late)
            if late >= 16 { self.stats.over16 += 1; self.stats.blocked += late }
            if late >= 50 { self.stats.over50 += 1 }
            if late >= 100 { self.stats.over100 += 1 }
            self.lock.unlock()
        }
    }

    /// What has been seen since the last call.
    func take() -> Stats {
        lock.lock()
        defer { stats = Stats(); lock.unlock() }
        return stats
    }
}

extension DebugSupport {
    static func performanceScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        // In the background the system slows the app down, and the numbers would be about that.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "performance check")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        // The check must not take the screen or the keyboard from the person at the Mac.
        for window in NSApp.windows { window.alphaValue = 0.02; window.ignoresMouseEvents = true }
        guard await wait(seconds: 20, { model.session != nil }), let session = model.session, let fake = model.environment.fakeConnector?.backend else {
            log("PERF no demo mailbox")
            return log("DONE")
        }
        // The demo's settings are shared by every demo on this Mac: another one may have left the calendar open.
        model.section = .mail
        let loaded = await wait(seconds: 30) { session.messageList.rows.count > 5 }
        log(String(format: "PERF launch: first rows %.0f ms after the process started, loaded=\(loaded) rows=\(session.messageList.rows.count)", sinceProcessStart() * 1000))
        _ = await wait(seconds: 30) { session.status.lastSyncedAt != nil }
        await PerformanceScene(model: model, session: session, fake: fake).run()
        log("DONE")
    }

    private static func sinceProcessStart() -> Double {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_starttime
        return Date().timeIntervalSince1970 - (Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }
}

/// The processor time the calling thread has used, in milliseconds. Unlike the time on the clock, it does not grow while
/// other programs keep the processors busy.
private func threadCPU() -> Double {
    var info = thread_basic_info(), count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
    let thread = mach_thread_self()
    defer { mach_port_deallocate(mach_task_self_, thread) }
    let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) } }
    guard result == KERN_SUCCESS else { return -1 }
    return Double(info.user_time.seconds + info.system_time.seconds) * 1000 + Double(info.user_time.microseconds + info.system_time.microseconds) / 1000
}

@MainActor
private struct PerformanceScene {
    typealias Debug = DebugSupport
    let model: AppModel
    let session: MailSession
    let fake: FakeBackend
    let monitor = StallMonitor()

    private var list: MessageListModel { session.messageList }
    private func id(_ role: MailboxRole) -> MailboxID? { session.sidebar.roleNodes.first { $0.role == role }?.id }
    private func ms(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 }

    func run() async {
        // One mode a launch: what the first one leaves running in the background would be counted against the second.
        let arguments = ProcessInfo.processInfo.arguments
        if let wanted = arguments.drop(while: { $0 != "-perf-mode" }).dropFirst().first.flatMap(InboxState.Mode.init(rawValue:)), wanted != list.inbox.mode {
            session.setInboxMode(wanted)
            _ = await Debug.wait(seconds: 10) { list.inbox.mode == wanted }
        }
        await fill()
        // What a real server takes to answer a small request.
        await fake.setDelay(.milliseconds(150))
        // The bodies loaded in advance and the look through old mail are over.
        try? await Task.sleep(for: .seconds(6))
        await suite(list.isSmart ? "smart" : "newest")
    }

    /// Everything the server has for Inbox, as after weeks of use.
    private func fill() async {
        await fake.setDelay(.zero)
        let goal = Int(ProcessInfo.processInfo.arguments.drop(while: { $0 != "-fake-large" }).dropFirst().first ?? "") ?? 0
        let started = ContinuousClock.now
        _ = monitor.take()
        var pages = 0
        while list.rows.count < goal, list.hasMore, pages < 200 {
            list.loadMore()
            _ = await Debug.wait(seconds: 20) { !list.isLoadingMore }
            pages += 1
        }
        try? await Task.sleep(for: .seconds(1))
        Debug.log(String(format: "PERF fill: rows=\(list.rows.count) conversations=\(list.conversations.count) pages=\(pages) in %.1f s; \(monitor.take().text); \(PerfCount.text)",
                         ms(ContinuousClock.now - started) / 1000))
    }

    private func suite(_ mode: String) async {
        // Above the other apps' windows without taking the keyboard from them: a covered window is not drawn at all.
        // On the screen for the system, so that it is drawn, and out of the way for the person: all but transparent,
        // and the pointer goes through it.
        Debug.mainWindow?.alphaValue = 0.02
        Debug.mainWindow?.ignoresMouseEvents = true
        Debug.mainWindow?.level = .floating
        Debug.mainWindow?.orderFrontRegardless()
        try? await Task.sleep(for: .seconds(1))
        Debug.log("PERF window: active=\(NSApp.isActive) visible=\(Debug.mainWindow?.occlusionState.contains(.visible) ?? false) size=\(Debug.mainWindow.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" } ?? "-")")
        Debug.log("PERF --- mode=\(mode) rows=\(list.rows.count) shown=\(list.displayOrder.count) sections=\(list.sections.map { "\($0.kind.rawValue):\($0.rows.count)" }.joined(separator: ","))")
        session.selectedMessageID = nil
        try? await Task.sleep(for: .milliseconds(500))
        let idle = threadCPU()
        try? await Task.sleep(for: .seconds(2))
        Debug.log(String(format: "PERF \(mode): two seconds of doing nothing: main cpu=%.0fms; \(monitor.take().text); \(PerfCount.text)", threadCPU() - idle))
        let order = list.displayOrder
        guard order.count > 60 else { return Debug.log("PERF too few rows") }

        // Opening: the body is on this Mac (the newest ones are loaded in advance), and not.
        await open(order[2], "\(mode): open, body on this Mac")
        await open(order[3], "\(mode): open the next one, body on this Mac")
        await open(order[55], "\(mode): open, body on the server")
        await open(order[2], "\(mode): open the first one again")
        if let thread = list.conversations.first(where: { $0.messages.count >= 3 })?.messages[0].id {
            await open(thread, "\(mode): open a conversation of \(list.conversation(of: thread)?.messages.count ?? 0), bodies on the server")
            await open(order[2], "\(mode): leave it")
            await open(thread, "\(mode): open the conversation again")
        }

        // The arrow key held down.
        session.selectedMessageID = order[5]
        try? await Task.sleep(for: .milliseconds(800))
        _ = monitor.take(); PerfCount.reset()
        var steps: [Double] = []
        let walk = ContinuousClock.now, walkCPU = threadCPU()
        for _ in 0..<30 {
            let started = ContinuousClock.now
            session.selectAdjacentMessage(1)
            steps.append(ms(ContinuousClock.now - started))
            try? await Task.sleep(for: .milliseconds(50))
        }
        let last = session.selectedMessageID
        let drawn = await Debug.wait(seconds: 10) { last.map(isShown) ?? true }
        let walked = ms(ContinuousClock.now - walk)
        try? await Task.sleep(for: .milliseconds(1500))
        Debug.log(String(format: "PERF \(mode): 30 steps down with the arrow: step avg=%.1fms max=%.1fms, last one shown=\(drawn) %.0f ms after the walk began; main cpu=%.0fms; \(monitor.take().text); \(PerfCount.text)",
                         steps.reduce(0, +) / Double(steps.count), steps.max() ?? 0, walked, threadCPU() - walkCPU))

        // Actions on the open message.
        if let id = session.selectedMessageID {
            await measure("\(mode): mark as unread", { session.toggleRead(id) }, until: { list.row(for: id)?.isRead == false })
            await measure("\(mode): mark as read", { session.toggleRead(id) }, until: { list.row(for: id)?.isRead == true })
            await measure("\(mode): archive the open message", { session.archiveSelected() }, until: { list.row(for: id) == nil }, settle: .milliseconds(1200))
        }

        // New mail while a message is open.
        let subject = "Perf arrival \(mode)"
        await measure("\(mode): a new message arrives", { Task { _ = try? await fake.deliver(subject: subject) } },
                      until: { list.rows.contains { $0.subject == subject } }, settle: .milliseconds(1200))

        // Another mailbox and back.
        if let archive = id(.archive), let inbox = id(.inbox) {
            await measure("\(mode): show Archive", { session.selectedMailboxID = archive }, until: { list.mailboxID == archive && list.state == .loaded })
            await measure("\(mode): back to Inbox", { session.selectedMailboxID = inbox }, until: { list.mailboxID == inbox && !list.rows.isEmpty })
        }

        await scroll(mode)

        // Typing in the search field.
        var typing: [Double] = []
        _ = monitor.take()
        let typingCPU = threadCPU()
        let word = "plans and dates"
        for end in word.indices.dropFirst() {
            let started = ContinuousClock.now
            session.search.query = String(word[...end])
            typing.append(ms(ContinuousClock.now - started))
            try? await Task.sleep(for: .milliseconds(90))
        }
        let found = ContinuousClock.now
        _ = await Debug.wait(seconds: 10) { !session.search.isSearching && !session.search.results.isEmpty }
        Debug.log(String(format: "PERF \(mode): typing a search of \(word.count) letters: key avg=%.1fms max=%.1fms, results=\(session.search.results.count) %.0f ms after the last key; main cpu=%.0fms; \(monitor.take().text); \(PerfCount.text)",
                         typing.reduce(0, +) / Double(typing.count), typing.max() ?? 0, ms(ContinuousClock.now - found), threadCPU() - typingCPU))
        await measure("\(mode): clear the search", { session.search.clear() }, until: { !session.search.isActive })
    }

    /// The page of the message is on the screen with its own height, and the column is not hidden.
    private func isShown(_ id: MessageID) -> Bool {
        session.conversation.drawnForDebug.contains(id) && session.conversation.isSettled
    }

    private func open(_ id: MessageID, _ name: String) async {
        guard session.selectedMessageID != id else { return }
        _ = monitor.take(); PerfCount.reset()
        let started = ContinuousClock.now, cpu = threadCPU()
        session.selectedMessageID = id
        let sync = ms(ContinuousClock.now - started)
        var prepared: Double?, shown: Double?
        while shown == nil, ContinuousClock.now - started < .seconds(5) {
            if prepared == nil, session.reader.header?.id == id, session.reader.content != nil { prepared = ms(ContinuousClock.now - started) }
            if isShown(id) { shown = ms(ContinuousClock.now - started) }
            try? await Task.sleep(for: .milliseconds(4))
        }
        try? await Task.sleep(for: .milliseconds(700))
        Debug.log(String(format: "PERF \(name): click=%.1fms html ready=%.0fms on screen=%.0fms (+120 ms of fade); main cpu=%.0fms; \(monitor.take().text); \(PerfCount.text)",
                         sync, prepared ?? -1, shown ?? -1, threadCPU() - cpu))
    }

    private func measure(_ name: String, _ action: () -> Void, until isDone: () -> Bool, settle: Duration = .milliseconds(600)) async {
        _ = monitor.take(); PerfCount.reset()
        let started = ContinuousClock.now, cpu = threadCPU()
        action()
        let sync = ms(ContinuousClock.now - started)
        var done: Double?
        while done == nil, ContinuousClock.now - started < .seconds(15) {
            if isDone() { done = ms(ContinuousClock.now - started) } else { try? await Task.sleep(for: .milliseconds(4)) }
        }
        try? await Task.sleep(for: settle)
        Debug.log(String(format: "PERF \(name): call=%.1fms done=%.0fms; main cpu=%.0fms; \(monitor.take().text); \(PerfCount.text)", sync, done ?? -1, threadCPU() - cpu))
    }

    /// The list goes under the pointer as with the wheel: two seconds, 80 points a frame.
    private func scroll(_ mode: String) async {
        session.selectedMessageID = nil
        try? await Task.sleep(for: .milliseconds(500))
        func scrollViews(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
        guard let content = Debug.mainWindow?.contentView,
              let view = scrollViews(content).max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else {
            return Debug.log("PERF \(mode): no list to scroll")
        }
        _ = monitor.take()
        let cpu = threadCPU()
        let top = view.contentView.bounds.origin
        for frame in 1...120 {
            view.contentView.scroll(to: NSPoint(x: top.x, y: top.y + CGFloat(frame) * 80))
            view.reflectScrolledClipView(view.contentView)
            try? await Task.sleep(for: .milliseconds(16))
        }
        let down = monitor.take(), downCPU = threadCPU() - cpu
        for frame in (0..<120).reversed() {
            view.contentView.scroll(to: NSPoint(x: top.x, y: top.y + CGFloat(frame) * 80))
            view.reflectScrolledClipView(view.contentView)
            try? await Task.sleep(for: .milliseconds(16))
        }
        Debug.log("PERF \(mode): scrolling the list 9600 pt down (document \(Int(view.documentView?.frame.height ?? 0)) pt): main cpu=\(Int(downCPU))ms \(down.text); and back: \(monitor.take().text); \(PerfCount.text)")
    }
}
#endif
