#if DEBUG
import AppKit
import SwiftUI

// `-debug-notification-access`: the rows of the settings that depend on what macOS allows, drawn off the screen: the
// notifications in each state, and the default email app when macOS refuses to change it. Meant for the demo (`-fake`): nothing
// is asked of macOS and nothing is shown.
extension DebugSupport {
    static func notificationAccessScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        let fake = FakeNotificationAccess()
        let access = NotificationAccess(service: fake)

        func picture(_ name: String) {
            let size = CGSize(width: 700, height: 560)
            let host = NSHostingView(rootView: GeneralSettingsView(preferences: model.preferences, loginItem: model.loginItem,
                                                                     mailHandler: model.mailHandler, access: access)
                .frame(width: size.width, height: size.height).background(Theme.Palette.canvas))
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: outputFolder.appendingPathComponent("access-\(name).png"))
        }

        check("access: unknown before macOS answers", access.permission == nil && !access.isProblem)
        for (state, name) in [(NotificationPermission.notAsked, "not-asked"), (.denied, "denied"), (.quiet, "quiet"), (.allowed, "allowed")] {
            fake.state = state
            await access.refresh()
            check("access: \(name)", access.permission == state && access.isProblem == (state == .notAsked || state == .denied), access.title)
            picture(name)
        }

        await access.sendTest()
        check("access: a test is sent and said so", fake.tests == 1 && access.isTestSent && access.detail.contains("Test sent"))
        picture("test-sent")

        fake.state = .notAsked
        await access.refresh()
        check("access: the word about the test goes with the permission", !access.isTestSent)
        await access.ask()
        check("access: asking allows", access.permission == .allowed && access.error == nil)

        fake.state = .notAsked
        fake.failure = NSError(domain: "debug", code: 1, userInfo: [NSLocalizedDescriptionKey: "Notifications are not allowed for this application"])
        await access.ask()
        check("access: a refusal of macOS is shown", access.permission == .notAsked && access.error != nil && access.isProblem, access.detail)
        picture("refused")

        // macOS refuses a sandboxed app that asks to open the email links: the user is shown where to choose it by hand.
        let stand = FakeMailHandler()
        let handler = MailHandler(service: stand)
        func handlerPicture(_ name: String) {
            let size = CGSize(width: 700, height: 760)
            let host = NSHostingView(rootView: GeneralSettingsView(preferences: model.preferences, loginItem: model.loginItem,
                                                                     mailHandler: handler, access: access)
                .frame(width: size.width, height: size.height).background(Theme.Palette.canvas))
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: outputFolder.appendingPathComponent("mailto-\(name).png"))
        }
        stand.failure = MailHandlerForbidden()
        await handler.makeDefault()
        check("mailto: a refusal of macOS leads to the settings of Mail",
              handler.isChosenByHand && handler.error == nil && !handler.isThisApp && stand.chooserOpenings == 1)
        handlerPicture("by-hand")
        stand.failure = NSError(domain: "debug", code: 2, userInfo: [NSLocalizedDescriptionKey: "Something else went wrong"])
        let other = MailHandler(service: stand)
        await other.makeDefault()
        check("mailto: another failure is told as it is", !other.isChosenByHand && other.error?.contains("Something else") == true)
        stand.failure = nil
        stand.isThisApp = true
        handler.refresh()
        check("mailto: chosen in Mail, the row says so", handler.isThisApp && handler.error == nil)

        // The same in the main window, above the list: the user who wants notifications is told that macOS will not show them.
        _ = await wait(seconds: 20) { model.session != nil }
        if let real = model.environment.notificationAccess as? FakeNotificationAccess, let session = model.session {
            _ = await wait(seconds: 20) { !session.messageList.rows.isEmpty }
            real.state = .denied
            await model.notificationAccess.refresh()
            check("access: the list says that macOS shows nothing", session.preferences.value.mailNotifications && model.notificationAccess.blocked == .denied)
            try? await Task.sleep(for: .milliseconds(600))
            snapshotWindows(named: "access-bar")
            real.state = .allowed
            await model.notificationAccess.refresh()
            check("access: and stops once it is allowed", model.notificationAccess.blocked == nil)
        }
        log("DONE")
    }
}
#endif
