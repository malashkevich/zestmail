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
                NewItemCommand(model: model)
                QuickAddCommand(model: model)
            }
            CommandGroup(replacing: .printItem) { DocumentCommands(model: model) }
            CommandMenu("Message") {
                Button("Reply") { model.session?.reply(.reply) }
                Button("Reply All") { model.session?.reply(.replyAll) }
                Button("Forward") { model.session?.reply(.forward) }
                Divider()
                MessageMenuItems(model: model)
                Divider()
                CreateEventCommand(model: model)
            }
            CommandGroup(after: .toolbar) {
                if let hubspot = model.session?.hubspot, hubspot.isOffered {
                    // ⇧H works in the window without the menu, see MailSession.handleKey.
                    Button("Show or Hide HubSpot") { hubspot.toggle() }
                }
                // ⇧P in the window, see MailSession.handleKey.
                Button("Show or Hide Person") { model.session?.person.toggle() }
                SectionCommands(model: model)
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

// Never disabled: the menu bar looks at the model again only when a menu is opened, and until then a key would do
// nothing, as at launch, before there was a mailbox. What to do is decided when the key is pressed.

/// One key for both sections: a new thing of the one on the screen.
private struct NewItemCommand: View {
    let model: AppModel

    var body: some View {
        Button(model.section == .calendar ? "New Event" : "New Message") {
            if model.section == .calendar, let editor = model.calendar?.editor {
                model.showMainWindow()
                editor.newEvent()
            } else {
                model.session?.compose()
            }
        }
        .keyboardShortcut("n", modifiers: .command)
    }
}

/// An event typed as a line of text, from either section.
private struct QuickAddCommand: View {
    let model: AppModel

    var body: some View {
        Button("Quick Add Event") {
            guard model.session != nil, let calendar = model.calendar else { return }
            model.showMainWindow()
            model.section = .calendar
            // The field would be under the open editor.
            if calendar.editor.form == nil { calendar.quickAdd.open() }
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
    }
}

/// An event from the open message. When it cannot be made, the window says why.
private struct CreateEventCommand: View {
    let model: AppModel

    var body: some View {
        Button("Create Event…") {
            // In the calendar no message is on the screen.
            guard model.section == .mail, let session = model.session else { return }
            model.showMainWindow()
            session.createEvent()
        }
        .keyboardShortcut("e", modifiers: [.command, .shift])
    }
}

/// Refreshing, and the switch between the mail and the calendar.
private struct SectionCommands: View {
    let model: AppModel

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Refresh") {
            model.session?.refresh()
            model.calendar?.refresh()
            model.contacts?.refresh()
        }
        .keyboardShortcut("r", modifiers: .command)
        Divider()
        // With Option: ⌘1…⌘9 belong to the mailboxes in the Account menu, and a key must have one owner.
        Button("Mail") { show(.mail) }
            .keyboardShortcut("1", modifiers: [.command, .option])
        Button("Calendar") { show(.calendar) }
            .keyboardShortcut("2", modifiers: [.command, .option])
        Button("Contacts") { openWindow(id: ContactsView.windowID) }
            .keyboardShortcut("3", modifiers: [.command, .option])
        Button("Subscriptions") { openWindow(id: SubscriptionsView.windowID) }
            .keyboardShortcut("4", modifiers: [.command, .option])
    }

    private func show(_ section: AppModel.Section) {
        if model.session != nil { model.section = section }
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
