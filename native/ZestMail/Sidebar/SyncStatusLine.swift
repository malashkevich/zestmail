import ZestEngine
import SwiftUI

/// The status line at the bottom of the sidebar: the connection to the server, unsent actions, the time of the
/// last check.
struct SyncStatusLine: View {
    let session: MailSession

    /// An action usually goes in a fraction of a second; report them only if they are delayed.
    @State private var showsPending = false

    private struct Content {
        var text: String
        var systemImage: String?
        var isWarning = false
        var isBusy = false
        /// Everything is in sync: a lime dot instead of an icon.
        var isUpToDate = false
        var help: String?
    }

    var body: some View {
        // Every half a minute, so that "Updated 2 min ago" does not freeze.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            line(content(now: context.date))
        }
        .frame(height: 36)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Hairline(color: Theme.Palette.sidebarHairline) }
        .task(id: session.pendingActionCount > 0) {
            guard session.pendingActionCount > 0 else {
                showsPending = false
                return
            }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { showsPending = true }
        }
    }

    @ViewBuilder
    private func line(_ content: Content?) -> some View {
        if let content {
            HStack(spacing: Theme.Space.s) {
                if content.isUpToDate {
                    // The dot with a soft halo, as in the design.
                    Circle()
                        .fill(Theme.Palette.zest)
                        .frame(width: 6, height: 6)
                        .background(Circle().fill(Theme.Palette.zest.opacity(0.18)).frame(width: 12, height: 12))
                        .frame(width: 14)
                } else if content.isBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 14)
                } else if let systemImage = content.systemImage {
                    Image(systemName: systemImage)
                        .font(Theme.Font.smallIcon)
                        .foregroundStyle(content.isWarning ? Theme.Palette.flag : Theme.Palette.sidebarSecondary)
                        .frame(width: 14)
                }
                Text(content.text)
                    .font(Theme.Font.meta)
                    .foregroundStyle(Theme.Palette.sidebarSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.leading, Theme.Space.l)
            .padding(.trailing, Theme.Space.m)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .help(content.help ?? content.text)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(content.help ?? content.text)
        } else {
            Color.clear
        }
    }

    private func content(now: Date) -> Content? {
        let status = session.status
        let pending = session.pendingActionCount
        let outgoing = session.outgoingCount
        // This does not pass by itself, unlike a missing network.
        if session.needsSignIn {
            return Content(text: "Sign in again to sync", systemImage: "exclamationmark.triangle", isWarning: true)
        }
        switch status.connection {
        case .offline:
            if outgoing > 0 {
                return Content(text: "Offline · \(Self.messages(outgoing)) to send", systemImage: "wifi.slash")
            }
            let text = pending == 0 ? "Offline"
                : "Offline · \(Self.changes(pending)) queued"
            return Content(text: text, systemImage: "wifi.slash")
        case .rateLimited:
            return Content(text: "Server is busy — retrying soon", systemImage: "hourglass",
                           help: "The mail server asked to slow down. Syncing will resume automatically.")
        case .idle, .online, .authenticationRequired:
            break
        }
        // Nobody knows whether these were sent: neither "sent" nor "not sent" would be true.
        let unsure = session.localDrafts.count { $0.mayHaveBeenSent }
        let failed = session.localDrafts.count { if case .failed = $0.state { !$0.mayHaveBeenSent } else { false } }
        if failed > 0 || unsure > 0 {
            let text = unsure == 0 ? "\(Self.messages(failed)) not sent"
                : failed == 0 ? "\(unsure) may have been sent"
                : "\(failed) not sent, \(unsure) may have been"
            let help = unsure == 0 ? nil
                : (failed == 0 ? "" : "\(Self.messages(failed)) not sent. ")
                + "\(Self.messages(unsure)) may have been sent: choose what to do above the message list."
            return Content(text: text, systemImage: "exclamationmark.triangle", isWarning: true, help: help)
        }
        if status.isSyncing { return Content(text: "Syncing…", isBusy: true) }
        if let error = status.lastError {
            return Content(text: error, systemImage: "exclamationmark.triangle", isWarning: true)
        }
        if showsPending, pending > 0 {
            return Content(text: "\(Self.changes(pending)) waiting to sync", systemImage: "arrow.triangle.2.circlepath")
        }
        return status.lastSyncedAt.map { Content(text: Self.updated($0, now: now), isUpToDate: true) }
    }

    private static func changes(_ count: Int) -> String {
        count == 1 ? "1 change" : "\(count) changes"
    }

    private static func messages(_ count: Int) -> String {
        count == 1 ? "1 message" : "\(count) messages"
    }

    private static func updated(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "Updated just now" }
        if minutes < 60 { return "Updated \(minutes) min ago" }
        return "Updated at \(date.formatted(date: .omitted, time: .shortened))"
    }
}
