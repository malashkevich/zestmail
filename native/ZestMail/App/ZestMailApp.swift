import SwiftUI

@main
struct ZestMailApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel(environment: .make())

    var body: some Scene {
        // One window: it shows one mailbox at a time.
        Window(Brand.name, id: "main") {
            RootView(model: model)
                .onAppear { delegate.model = model }
        }
        // Without a title bar: the content takes the full height, the traffic lights sit on the dark sidebar.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                CommandButton("app.new", model: model)
                CommandButton("app.quickAdd", model: model)
            }
            CommandGroup(replacing: .printItem) { DocumentCommands(model: model) }
            CommandMenu("Message") {
                MessageMenuItems(model: model)
            }
            CommandGroup(after: .toolbar) {
                if let hubspot = model.session?.hubspot, hubspot.isOffered {
                    // ⇧H works in the window without the menu, see MailSession.handleKey.
                    Button("Show or Hide HubSpot") { hubspot.toggle() }
                }
                CommandButton("app.person", model: model)
                CommandButton("app.palette", model: model)
                CommandButton("app.refresh", model: model)
                Divider()
                // With Option: ⌘1…⌘9 belong to the mailboxes in the Account menu, and a key must have one owner.
                CommandButton("go.mail", model: model)
                CommandButton("go.calendar", model: model)
                CommandButton("go.contacts", model: model)
                CommandButton("go.subscriptions", model: model)
                Divider()
            }
            CommandMenu("Account") {
                AccountMenuItems(model: model, isMenuBar: true)
            }
        }
        Window("Contacts", id: ContactsView.windowID) {
            ContactsView(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(ContactsView.size)
        .defaultLaunchBehavior(.suppressed)
        // Its menu item is with the sections.
        .commandsRemoved()
        Window("Subscriptions", id: SubscriptionsView.windowID) {
            SubscriptionsView(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(SubscriptionsView.size)
        .defaultLaunchBehavior(.suppressed)
        .commandsRemoved()
        Settings {
            SettingsView(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(SettingsLayout.size)
    }
}

/// Quitting the app: open messages are saved, outgoing ones get time to go. Closing the window is not quitting: new
/// mail keeps coming, with notifications and the number in the Dock.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel? {
        didSet {
            guard let model, !early.isEmpty else { return }
            model.open(early)
            early = []
        }
    }
    /// Links that came before the window: opening one can launch the app.
    private var early: [URL] = []
    private var isFinishing = false

    func application(_ application: NSApplication, open urls: [URL]) {
        if let model { model.open(urls) } else { early += urls }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.hasUnfinishedMail else { return .terminateNow }
        guard !isFinishing else { return .terminateLater }
        isFinishing = true
        Task {
            await model.finishOutgoing(timeout: .seconds(10))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
