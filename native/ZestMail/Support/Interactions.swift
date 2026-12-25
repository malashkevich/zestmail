import AppKit
import SwiftUI

// How the app answers the pointer, in one place: a fill that fades in under it and gets stronger while the button is down, a
// highlight that slides to the new choice, a banner that comes from an edge. The timing is in `Motion`.

extension Motion {
    /// The latest event was a key. What it changes changes at once: repeated keys must not chase an animation.
    @MainActor static var isByKey: Bool {
        switch NSApp.currentEvent?.type {
        case .keyDown, .keyUp, .flagsChanged: true
        default: false
        }
    }
}

extension View {
    /// Whether the pointer is over the view. Everything the view draws by it fades, and nothing else does.
    func trackingHover(_ isHovered: Binding<Bool>) -> some View {
        onHover { isInside in withMotion(Motion.quick) { isHovered.wrappedValue = isInside } }
    }

    /// `motion(_:value:)` for a choice that both the pointer and the keys can move: with the keys it stays instant.
    func pointerMotion<Value: Equatable>(_ animation: Animation, value: Value) -> some View {
        modifier(PointerMotionModifier(animation: animation, value: value))
    }
}

private struct PointerMotionModifier<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: Value

    func body(content: Content) -> some View {
        content.animation(reduceMotion || Motion.isByKey ? nil : animation, value: value)
    }
}

/// A flat button: only its label at rest, a fill under the pointer, a stronger one while it is down.
struct FlatButtonStyle: ButtonStyle {
    var radius = Theme.Radius.small
    /// The colour of the label at rest and when it is lit. nil: the label has its own.
    var text: Color?
    var litText: Color?
    /// The fill of a chosen row: neither the pointer nor a press changes it. nil: the row is not chosen.
    var chosen: Color?
    /// At rest.
    var rest = Color.clear
    var hover = Theme.Palette.hover
    var pressed = Theme.Palette.pressed
    /// Lit without the pointer too: what the button opens is open.
    var isLit = false
    /// How far the fill reaches past the label on both sides, for a row whose text stands in line with what is around it.
    var overhang: CGFloat = 0
    /// As much as the system's plain style.
    var disabledOpacity = 0.43

    /// A row or a button of the sidebar, which is dark in both themes. A press looks like the choice it is about to make.
    static func sidebar(radius: CGFloat = 7, isChosen: Bool = false, isLit: Bool = false) -> FlatButtonStyle {
        FlatButtonStyle(radius: radius, chosen: isChosen ? Theme.Palette.sidebarSelected : nil, hover: Theme.Palette.sidebarHover,
                        pressed: Theme.Palette.sidebarSelected, isLit: isLit)
    }

    func makeBody(configuration: Configuration) -> some View { Face(style: self, configuration: configuration) }

    private struct Face: View {
        let style: FlatButtonStyle
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            let isLit = isEnabled && (isHovered || style.isLit)
            label(isLit: isLit)
                .background(RoundedRectangle(cornerRadius: style.radius)
                    .fill(style.chosen ?? (configuration.isPressed && isEnabled ? style.pressed : isLit ? style.hover : style.rest))
                    .motion(Motion.quick, value: configuration.isPressed)
                    .pointerMotion(Motion.quick, value: [style.chosen, style.rest])
                    .padding(.horizontal, -style.overhang))
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : style.disabledOpacity)
                .trackingHover($isHovered)
        }

        @ViewBuilder private func label(isLit: Bool) -> some View {
            if let text = style.text { configuration.label.foregroundStyle(isLit ? style.litText ?? text : text) } else { configuration.label }
        }
    }
}

/// A button that is only words, maybe with a small mark: they light up under the pointer and pale while it is down.
struct TextButtonStyle: ButtonStyle {
    var text = Theme.Palette.textTertiary
    var litText = Theme.Palette.textPrimary

    /// On a banner, which is dark in both themes, so lime is readable as text.
    static let banner = TextButtonStyle(text: Theme.Palette.zest, litText: Theme.Palette.sidebarTextStrong)

    func makeBody(configuration: Configuration) -> some View { Face(style: self, configuration: configuration) }

    private struct Face: View {
        let style: TextButtonStyle
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .foregroundStyle(isHovered && isEnabled ? style.litText : style.text)
                .contentShape(Rectangle())
                .opacity(!isEnabled ? 0.43 : configuration.isPressed ? 0.6 : 1)
                .motion(Motion.quick, value: configuration.isPressed)
                .trackingHover($isHovered)
        }
    }
}

/// The surface of a lime button: a shade lighter under the pointer; while it is down it gives way a little.
struct LimeSurface: ViewModifier {
    let isPressed: Bool
    var radius = Theme.Radius.medium
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius)
                .fill(isHovered && isEnabled ? Theme.Palette.zestHover : Theme.Palette.zest)
                .opacity(isPressed ? 0.82 : 1))
            .contentShape(Rectangle())
            .scaleEffect(isPressed ? 0.97 : 1)
            .motion(Motion.quick, value: isPressed)
            .trackingHover($isHovered)
    }
}

extension View {
    /// Shown as soon as it is ready, with a short fade if the pointer has asked for it. What is not ready any more goes at once: it
    /// belongs to something else. Only the opacity moves, not the size that comes with the same change.
    func fadesIn(when isReady: Bool) -> some View { modifier(FadeInModifier(isReady: isReady)) }
}

/// Driven by a state of its own, not by `animation(_:body:)`: that one could stay at zero for good when the main thread was held up in
/// the wrong moment, and a message must never remain invisible.
private struct FadeInModifier: ViewModifier {
    let isReady: Bool
    @State private var isShown = false

    func body(content: Content) -> some View {
        content
            .opacity(isReady && isShown ? 1 : 0)
            .onChange(of: isReady, initial: true) {
                if isReady, !Motion.isByKey { withMotion(Motion.quick) { isShown = true } } else { isShown = isReady }
            }
    }
}

extension AnyTransition {
    /// A banner: it comes a few points from its edge of the window and fades where it is. The next one takes its place without the
    /// two passing each other.
    static func banner(from edge: VerticalEdge) -> AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(y: edge == .bottom ? 10 : -10)), removal: .opacity)
    }

    /// A part of a form or a list that opens under what is above it.
    static var reveal: AnyTransition { .opacity.combined(with: .offset(y: -4)) }

    /// The check mark of a finished action.
    static var mark: AnyTransition { .opacity.combined(with: .scale(scale: 0.4)) }
}

extension View {
    /// One segment of a control whose highlight is drawn by `segmentHighlight`.
    func segment(_ id: some Hashable, in namespace: Namespace.ID) -> some View { matchedGeometryEffect(id: id, in: namespace) }

    /// The highlight of a segmented control. There is one for all segments, so it slides from the old choice to the new one.
    func segmentHighlight(_ selection: some Hashable, in namespace: Namespace.ID, radius: CGFloat = Theme.Radius.small,
                          fill: Color = Theme.Palette.segment, hasShadow: Bool = true) -> some View {
        background {
            RoundedRectangle(cornerRadius: radius)
                .fill(fill)
                .shadow(color: hasShadow ? Theme.Palette.shadow : .clear, radius: 1, y: 1)
                .matchedGeometryEffect(id: selection, in: namespace, isSource: false)
                .pointerMotion(Motion.layout, value: selection)
        }
    }
}
