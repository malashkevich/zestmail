import Foundation
import ZestCore

extension ImapBackend {
    /// IDLE watches Inbox on a connection of its own; the other folders are checked on a timer, because IDLE sees
    /// only the selected folder.
    public func events() -> AsyncStream<BackendEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: BackendEvent.self, bufferingPolicy: .bufferingNewest(4))
        let task = Task { [weak self, timing] in
            let hasIdle = IdleFlag()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in await self?.watchInbox(continuation, hasIdle) }
                group.addTask {
                    while !Task.isCancelled {
                        let pause = await hasIdle.isOn ? timing.pollInterval : timing.pollIntervalWithoutIdle
                        guard (try? await Task.sleep(for: pause)) != nil else { return }
                        continuation.yield(.changed(.account))
                    }
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private actor IdleFlag {
        private(set) var isOn = false
        func set(_ value: Bool) { isOn = value }
    }

    /// Returns only when cancelled or if the server has no IDLE.
    private func watchInbox(_ events: AsyncStream<BackendEvent>.Continuation, _ hasIdle: IdleFlag) async {
        var failures = 0, isFirst = true
        while !Task.isCancelled {
            var session: (any ImapSession)?
            do {
                let opened = try await connections.opener.mailbox()
                session = opened
                let inbox = try await opened.folders().first { ImapFolders.isInbox($0.path) }?.path ?? "INBOX"
                _ = try await opened.select(inbox)
                // While there was no connection anything could have happened
                if !isFirst { events.yield(.changed(.mailbox(RemoteMailboxID(inbox)))) }
                isFirst = false
                await hasIdle.set(true)
                while true {
                    let changed = try await opened.waitForChange(upTo: timing.idleWindow)
                    failures = 0
                    if changed { events.yield(.changed(.mailbox(RemoteMailboxID(inbox)))) }
                }
            } catch {
                await session?.close()
                await hasIdle.set(false)
                if Task.isCancelled || error is CancellationError { return }
                if case ImapFailure.refused = error {
                    ImapLog.event("the server has no IDLE, checking on a timer")
                    return
                }
                failures += 1
                ImapLog.failure("idle: interrupted, \(ImapLog.name(error)), attempt \(failures)")
                let pause: Duration
                if case ImapFailure.loginRefused = error { pause = timing.refusedPause } else {
                    pause = min(timing.reconnectMax, timing.reconnectBase * (1 << min(failures - 1, 10)))
                }
                guard (try? await Task.sleep(for: pause)) != nil else { return }
            }
        }
    }
}
