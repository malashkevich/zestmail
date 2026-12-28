#if DEBUG
import AppKit
import SwiftUI
import ZestCore
import ZestStore

// `-debug-list-look`: pictures of the message list and nothing else, for work on how it looks. The Smart inbox with and
// without an open conversation, the Classic one, compact rows, another mailbox, a search, the banners at the bottom; each in the light
// theme and the dark one. Meant for the demo (`-fake`), with `-debug-unseen`.
extension DebugSupport {
    static func listLookScenario(model: AppModel) async {
        try? FileManager.default.removeItem(at: outputFolder)
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        guard await wait(seconds: 20, { model.session != nil }), let session = model.session else { return log("DONE") }
        let list = session.messageList
        NSApp.appearance = NSAppearance(named: .aqua)
        model.section = .mail
        _ = await wait(seconds: 20) { !list.rows.isEmpty && session.status.lastSyncedAt != nil }

        func shoot(_ name: String) async {
            try? await Task.sleep(for: .milliseconds(900))
            snapshotWindows(named: name)
            await snapshotDark(named: name + "-dark")
        }

        session.openInbox()
        _ = await wait(seconds: 10) { list.isInbox && list.state == .loaded }
        session.setInboxMode(.smart)
        await shoot("look-smart")
        session.selectedMessageID = list.rows.first { !$0.isRead }?.id ?? list.rows.first?.id
        await shoot("look-smart-open")
        session.selectedMessageID = nil

        // The sections of new mail folded, so that Seen with its marks of the kind of mail is in sight.
        let folded = list.sections.filter { $0.kind != .seen && $0.isCollapsed == false }.map(\.kind)
        for kind in folded { list.toggleCollapsed(kind) }
        await shoot("look-smart-seen")
        for kind in folded { list.toggleCollapsed(kind) }

        session.setInboxMode(.newest)
        try? await Task.sleep(for: .seconds(1))
        await shoot("look-classic")

        let density = session.preferences.value.listDensity
        session.preferences.value.listDensity = .compact
        await shoot("look-compact")
        session.preferences.value.listDensity = density
        session.setInboxMode(.smart)

        if let other = session.sidebar.roleNodes.first(where: { $0.role == .sent || $0.role == .archive })?.id {
            session.selectedMailboxID = other
            _ = await wait(seconds: 10) { !list.isInbox && list.state == .loaded }
            await shoot("look-mailbox")
            session.openInbox()
        }

        session.search.query = "re"
        _ = await wait(seconds: 5) { !session.search.results.isEmpty }
        await shoot("look-search")
        session.search.clear()

        // What went wrong and what was done, in one stack at the bottom of the window.
        session.showActionToast("Archived", canUndo: true)
        session.showNotice("Couldn’t move “Q4 report and notes”. The server is not answering.")
        await shoot("look-notice")

        NSApp.appearance = nil
        log("DONE")
    }
}
#endif
