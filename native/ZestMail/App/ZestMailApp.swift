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
                Button("New Message") { model.session?.compose() }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(model.session == nil)
            }
            CommandMenu("Message") {
                Button("Reply") { model.session?.reply(.reply) }
                Button("Reply All") { model.session?.reply(.replyAll) }
                Button("Forward") { model.session?.reply(.forward) }
            }
            CommandGroup(after: .toolbar) {
                if let hubspot = model.session?.hubspot, hubspot.isOffered {
                    // ⇧H works in the window without the menu, see MailSession.handleKey.
                    Button("Show or Hide HubSpot") { hubspot.toggle() }
                }
                Button("Refresh") {
                    model.session?.refresh()
                    model.calendar?.refresh()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.session == nil)
                Divider()
                Button("Mail") { model.section = .mail }
                    .keyboardShortcut("1", modifiers: .command)
                    .disabled(model.session == nil)
                Button("Calendar") { model.section = .calendar }
                    .keyboardShortcut("2", modifiers: .command)
                    .disabled(model.session == nil)
                Divider()
            }
            CommandMenu("Account") {
                AccountMenuItems(model: model, isMenuBar: true)
            }
        }
        Settings {
            SettingsView(loginItem: model.loginItem)
        }
    }
}

/// Quitting the app: open messages are saved, outgoing ones get time to go. Closing the window is not quitting: new
/// mail keeps coming, with notifications and the number in the Dock.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var isFinishing = false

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
