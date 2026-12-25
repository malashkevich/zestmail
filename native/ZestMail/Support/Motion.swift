import SwiftUI

/// The motion of the app in one place: every animation takes its timing from here, so the app moves as one thing.
/// Short and quiet: an animation explains what happened and never makes the user wait.
enum Motion {
    /// Hover, press, focus, a dot that goes out: a change of one small thing in place.
    static let quick = Animation.easeOut(duration: 0.12)
    /// Something appears or disappears: a toast, a popover part, a disclosure.
    static let standard = Animation.easeOut(duration: 0.18)
    /// Rows that move, leave or arrive in a list; panels that slide.
    static let layout = Animation.spring(response: 0.32, dampingFraction: 0.86)
    /// A thing that answers a finished action: a check mark, a sent message.
    static let confirm = Animation.spring(response: 0.28, dampingFraction: 0.7)

    /// How long a row that was just read stays in its place before it moves to the section of seen ones.
    static let settleDelay: Duration = .milliseconds(450)
}

extension View {
    /// `animation(_:value:)` that keeps the change but drops the movement when the system asks for less motion.
    func motion<Value: Equatable>(_ animation: Animation, value: Value) -> some View {
        modifier(MotionModifier(animation: animation, value: value))
    }
}

private struct MotionModifier<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: Value

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

/// `withAnimation` that does the change at once when the system asks for less motion.
@MainActor
func withMotion<Result>(_ animation: Animation, _ body: () throws -> Result) rethrows -> Result {
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return try body() }
    return try withAnimation(animation, body)
}
