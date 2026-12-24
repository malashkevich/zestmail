import SwiftUI
import ZestCore
import ZestStore

/// Conversations being dragged from the list to the sidebar. The app draws the drag itself: it never leaves the window,
/// so the messages need no form that other apps could receive.
@Observable @MainActor
final class MailDrag {
    struct Load: Equatable {
        var messages: [MessageID]
        var title: String
        /// How many, if `messages` are all messages of theirs.
        var conversations: Int?
        /// The row under the pointer.
        var origin: MessageID?
    }

    private(set) var load: Load?
    /// In window coordinates.
    private(set) var location: CGPoint = .zero
    /// The sidebar row under the pointer, if it can take the messages.
    private(set) var target: MailboxID?

    /// The sidebar rows on the screen, and the part of the window where they are visible.
    @ObservationIgnored private var frames: [MailboxID: CGRect] = [:]
    @ObservationIgnored var visibleArea: CGRect = .infinite

    func setFrame(_ frame: CGRect?, of mailbox: MailboxID) { frames[mailbox] = frame }

    func mailbox(at point: CGPoint) -> MailboxID? {
        guard visibleArea.contains(point) else { return nil }
        return frames.first { $0.value.contains(point) }?.key
    }

    /// The middle of the row, for the self-check.
    func center(of mailbox: MailboxID) -> CGPoint? { frames[mailbox].map { CGPoint(x: $0.midX, y: $0.midY) } }

    func drag(_ load: Load, to point: CGPoint, accepts: (MailboxID) -> Bool) {
        if self.load != load { self.load = load }
        location = point
        let target = mailbox(at: point).flatMap { accepts($0) ? $0 : nil }
        if self.target != target { self.target = target }
    }

    /// The button is released: returns where the messages go.
    func finish() -> MailboxID? {
        defer { cancel() }
        return target
    }

    func cancel() {
        load = nil
        target = nil
    }
}

/// What the pointer carries.
struct MailDragOverlay: View {
    let drag: MailDrag

    var body: some View {
        GeometryReader { geometry in
            if let load = drag.load {
                let origin = geometry.frame(in: .global).origin
                HStack(spacing: 6) {
                    Image(systemName: "envelope").font(Theme.Font.smallIcon)
                    Text(load.title).font(Theme.Font.smallMedium).lineLimit(1)
                }
                .foregroundStyle(Theme.Palette.textPrimary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .frame(maxWidth: 240)
                .fixedSize()
                .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.control)
                    .shadow(color: Theme.Palette.shadow, radius: 6, y: 2))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
                .offset(x: drag.location.x - origin.x + 12, y: drag.location.y - origin.y + 8)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension MailSession {
    /// The selection if the row is in it.
    func dragLoad(_ row: MessageRow) -> MailDrag.Load {
        let targets = targets(of: row.id)
        let title = targets.conversations.map { "\($0) \(search.isActive ? "message" : "conversation")\($0 == 1 ? "" : "s")" }
        return .init(messages: targets.messages, title: title ?? (row.subject.isEmpty ? "(No Subject)" : row.subject),
                     conversations: targets.conversations, origin: row.id)
    }
}

extension View {
    /// The row can be dragged to a mailbox of the sidebar.
    func draggableToSidebar(_ row: MessageRow, session: MailSession) -> some View {
        gesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                guard RowActions(session: session).canMove else { return }
                let load = session.drag.load ?? session.dragLoad(row)
                session.drag.drag(load, to: value.location) { session.canDrop(on: $0) }
            }
            .onEnded { _ in
                let load = session.drag.load
                if let mailbox = session.drag.finish(), let load { session.move(load.messages, to: mailbox, conversations: load.conversations) }
            })
            // The message has left the list: nobody will report the end of the drag.
            .onDisappear { if session.drag.load?.origin == row.id { session.drag.cancel() } }
    }

    /// The row of the sidebar takes dragged messages.
    func dropTarget(_ mailbox: MailboxID?, session: MailSession) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if let mailbox { session.drag.setFrame(frame, of: mailbox) }
        }
        .onDisappear { if let mailbox { session.drag.setFrame(nil, of: mailbox) } }
        .overlay {
            if let mailbox, session.drag.target == mailbox {
                RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.Palette.zest, lineWidth: 1.5)
            }
        }
    }
}
