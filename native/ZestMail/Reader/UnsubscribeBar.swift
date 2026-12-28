import SwiftUI

/// The line above a message from a mailing list: "Unsubscribe", the question before it, and how it went.
struct UnsubscribeBar: View {
    let model: UnsubscribeModel
    /// nil: the message is not in Inbox.
    let archive: (() -> Void)?

    var body: some View {
        NoticeBar { label() } buttons: { buttons }
            .motion(Motion.standard, value: model.step)
    }

    /// `isShort`: next to another notice in the same bar.
    func label(isShort: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Image(systemName: icon)
                .font(Theme.Font.smallIcon)
                .foregroundStyle(isFailed ? Theme.Palette.danger : Theme.Palette.textTertiary)
            Text(isShort && !model.isUnsubscribed ? "Mailing list" : text)
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textSecondary)
        }
        .help(isShort ? text : "")
    }
    private var isFailed: Bool { if case .failed = model.step { true } else { false } }

    private var icon: String {
        if isFailed { return "exclamationmark.triangle" }
        return model.isUnsubscribed ? "checkmark" : "newspaper"
    }

    private var text: String {
        switch model.step {
        case .start: return model.isUnsubscribed ? "Unsubscribed" : "This message is from a mailing list"
        case .asking:
            if case .mail = model.method { return "Unsubscribe by sending a message to \(model.destination)?" }
            return "The sender couldn’t be verified. Send the request to \(model.destination)?"
        case .working: return "Unsubscribing…"
        case .onPage: return "Finish on the page at \(model.destination)"
        case .failed(let reason): return "Couldn’t unsubscribe. \(reason)"
        }
    }

    @ViewBuilder var buttons: some View {
        HStack(spacing: Theme.Space.s) {
            switch model.step {
            case .start:
                if !model.isUnsubscribed {
                    button("Unsubscribe", isMain: true, action: model.start)
                } else if model.hasJustLeft, let archive {
                    button("Archive", isMain: true, action: archive)
                }
            case .asking:
                button("Cancel", action: model.dismiss)
                button({ if case .mail = model.method { "Send Message" } else { "Send Request" } }(), isMain: true, action: model.send)
            case .working: ProgressView().controlSize(.mini)
            case .onPage:
                button("Not Now", action: model.dismiss)
                button("I’ve Unsubscribed", isMain: true, action: model.confirmPage)
            case .failed:
                button("Cancel", action: model.dismiss)
                if model.page != nil { button("Open Page", action: model.goToPage) }
                button("Try Again", isMain: true, action: model.send)
            }
        }
    }

    private func button(_ title: String, isMain: Bool = false, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(SubtleButtonStyle(tint: isMain ? Theme.Palette.accentText : Theme.Palette.textPrimary))
            .fixedSize()
    }
}
