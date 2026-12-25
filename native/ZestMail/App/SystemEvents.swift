import AppKit
import Network

/// Events of the process as a whole. There is one of these per app, however many mailboxes are open: the app model
/// passes the events on.
@MainActor
final class SystemEvents {
    /// The Mac woke up or the network came back.
    var onConnection: () -> Void = {}
    /// The clock or the time zone was changed, or another day has begun.
    var onClockChange: () -> Void = {}
    /// The user returned to the app.
    var onActivation: () -> Void = {}
    /// A key press in any window of the app. true means it has been handled and goes no further.
    var onKey: (NSEvent) -> Bool = { _ in false }

    private var observers: [any NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var keyMonitor: Any?
    private var activity: (any NSObjectProtocol)?

    /// A repeated call does nothing.
    func start() {
        guard activity == nil else { return }
        // Without this, macOS slows the app down once its windows are hidden, and new mail comes late. The Mac may
        // still sleep.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Checking for new mail")
        let wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onConnection() }
        }
        let active = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onActivation() }
        }
        let clock = [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange, .NSCalendarDayChanged].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onClockChange() }
            }
        }
        observers = [wake, active] + clock

        // Message keys work with any focus in the window (list, reader) except while typing text. By key code,
        // not by character: the keyboard layout does not matter.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // The monitor is called on the main thread; the event goes no further than that.
            nonisolated(unsafe) let event = event
            let handled = MainActor.assumeIsolated { self?.onKey(event) ?? false }
            return handled ? nil : event
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.onConnection() }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    func stop() {
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}
