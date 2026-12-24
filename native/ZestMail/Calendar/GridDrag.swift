import AppKit
import SwiftUI
import ZestStore

/// The mouse over the day and week views while something is dragged. The strip of all-day events and the scrolling
/// hours are one surface for it: an event can cross from one to the other, and the hours scroll when the mouse comes
/// near their edge.
@MainActor
final class GridDrag {
    enum Item {
        /// A new event, drawn down a day.
        case draw(on: Date)
        /// An event among the hours.
        /// - Parameter lowerEdge: a drag that starts below this height of the day changes the length.
        case block(EventOccurrence, on: Date, lowerEdge: CGFloat)
        /// A bar in the all-day strip.
        case bar(EventOccurrence)
    }

    /// What the view tells about itself, in the space both parts share.
    struct Layout {
        /// The visible part of the hours. Whatever is above it belongs to the strip.
        var hours = CGRect.zero
        /// Where the first day starts, after the hour labels.
        var gutter: CGFloat = 0
        var hourHeight: CGFloat = 1
        /// The space above midnight inside the scrolled content.
        var inset: CGFloat = 0
    }

    var layout = Layout()
    /// The scroll view of the hours.
    weak var scrollView: NSScrollView?

    private unowned let editor: CalendarEditor
    private unowned let calendar: CalendarModel
    private var item: Item?
    /// Where the drag began: the day, and the height from midnight.
    private var start: (column: Int, y: CGFloat) = (0, 0)
    private var location = CGPoint.zero
    private var scrolling: Task<Void, Never>?

    /// How close to the edge the mouse has to be, and how long it has to stay there: an event on its way to the strip
    /// must not make the hours run.
    private static let edge: CGFloat = 32
    private static let delay = Duration.milliseconds(250)
    /// Points per second at the very edge and beyond it.
    private static let fastest: CGFloat = 720

    init(editor: CalendarEditor, calendar: CalendarModel) {
        self.editor = editor
        self.calendar = calendar
    }

    /// The mouse has moved.
    func update(_ item: Item, from first: CGPoint, to location: CGPoint) {
        if self.item == nil { start = (column(at: first.x), y(first.y)) }
        self.item = item
        self.location = location
        apply()
        scrollIfNeeded()
    }

    /// The mouse is released.
    func end() async {
        stop()
        await editor.drop()
    }

    /// Forgets the drag without touching the event.
    func stop() {
        item = nil
        scrolling?.cancel()
        scrolling = nil
    }

    private func apply() {
        guard let item, !calendar.days.isEmpty else { return }
        let column = column(at: location.x), y = y(location.y)
        let isOverStrip = location.y < layout.hours.minY
        switch item {
        case let .draw(day):
            editor.draw(on: day, from: minutes(start.y), to: minutes(y))
        case let .block(occurrence, day, lowerEdge):
            if start.y >= lowerEdge {
                editor.resize(occurrence, on: day, minutes: minutes(y - start.y))
            } else if isOverStrip {
                editor.moveToAllDay(occurrence, on: calendar.days[column])
            } else {
                editor.move(occurrence, days: column - start.column, minutes: minutes(y - start.y))
            }
        case let .bar(occurrence):
            if isOverStrip {
                editor.move(occurrence, days: column - start.column)
            } else {
                editor.moveToHours(occurrence, on: calendar.days[column], minute: minutes(y))
            }
        }
    }

    // MARK: - Places

    /// The hour that begins at this moment can be seen without scrolling, whatever the day. false if it is not known.
    func isInSight(_ date: Date) -> Bool {
        guard let clip = scrollView?.contentView, scrollView?.window != nil else { return false }
        let parts = calendar.calendar.dateComponents([.hour, .minute], from: date)
        let top = layout.inset + (CGFloat(parts.hour ?? 0) + CGFloat(parts.minute ?? 0) / 60) * layout.hourHeight
        return top >= clip.bounds.minY && min(top + layout.hourHeight, layout.inset + 24 * layout.hourHeight) <= clip.bounds.maxY
    }

    /// The height from midnight of a place on the screen.
    private func y(_ y: CGFloat) -> CGFloat { y - layout.hours.minY + offset - layout.inset }

    private var offset: CGFloat { scrollView?.contentView.bounds.minY ?? 0 }

    private func minutes(_ height: CGFloat) -> Double { height / layout.hourHeight * 60 }

    private func column(at x: CGFloat) -> Int {
        let count = calendar.days.count, width = (layout.hours.width - layout.gutter) / CGFloat(max(count, 1))
        let index = Int(((x - layout.hours.minX - layout.gutter) / max(width, 1)).rounded(.down))
        return min(max(index, 0), max(count - 1, 0))
    }

    // MARK: - Scrolling

    /// Points per second at the present place of the mouse; negative is up.
    private var speed: CGFloat {
        guard let item, layout.hours.height > Self.edge * 3 else { return 0 }
        let above = layout.hours.minY + Self.edge - location.y, below = location.y - (layout.hours.maxY - Self.edge)
        if below > 0 { return min(below / Self.edge, 1) * Self.fastest }
        guard above > 0 else { return 0 }
        if location.y < layout.hours.minY {
            // Over the strip an event is all-day, and the hours have nothing to do with it.
            switch item {
            case .draw: break
            case let .block(_, _, lowerEdge): if start.y < lowerEdge { return 0 }
            case .bar: return 0
            }
        }
        return -min(above / Self.edge, 1) * Self.fastest
    }

    private func scrollIfNeeded() {
        guard speed != 0, editor.isDragging else {
            scrolling?.cancel()
            scrolling = nil
            return
        }
        guard scrolling == nil else { return }
        scrolling = Task { [weak self] in
            try? await Task.sleep(for: Self.delay)
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                let now = ContinuousClock.now
                // By the time that has passed, so that late frames do not slow it down; a long pause must not make it jump.
                guard !Task.isCancelled, let self, self.scroll(for: min((now - last) / .seconds(1), 0.1)) else { break }
                last = now
            }
            if !Task.isCancelled { self?.scrolling = nil }
        }
    }

    /// - Returns: false when there is nothing more to scroll for.
    private func scroll(for seconds: Double) -> Bool {
        // Esc cancels the drag while the mouse is still down.
        guard editor.isDragging, speed != 0, let scrollView, let content = scrollView.documentView else { return false }
        let clip = scrollView.contentView
        let target = min(max(0, clip.bounds.minY + speed * seconds), max(0, content.frame.height - clip.bounds.height))
        guard target != clip.bounds.minY else { return false }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))
        scrollView.reflectScrolledClipView(clip)
        // The mouse stands still, but there is another hour under it.
        apply()
        return true
    }
}

/// Finds the scroll view it is placed in.
struct ScrollViewReporter: NSViewRepresentable {
    let report: (NSScrollView?) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) { view.report = report }

    final class Probe: NSView {
        var report: ((NSScrollView?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { report?(enclosingScrollView) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
