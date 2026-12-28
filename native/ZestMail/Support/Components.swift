import AppKit
import SwiftUI

// Common interface elements in a single style: round buttons, separators, states, toasts.

/// A button tooltip: the title, the key and a note if the action is not supported yet.
enum ActionHint {
    static let comingSoon = "Coming soon"

    static func text(_ title: String, key: String? = nil, available: Bool = true) -> String {
        var text = title
        if let key { text += "  \(key)" }
        if !available { text += " — \(comingSoon)" }
        return text
    }
}

/// A thin separator line (1 px).
struct Hairline: View {
    var color: Color = Theme.Palette.hairline
    var vertical = false

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

/// A round button with an icon (the reader toolbar, composing a message).
struct RoundIconButton: View {
    let systemImage: String
    let help: String
    var isEnabled = true
    /// The active state (for example, the message is already flagged): the icon has the `activeTint` color.
    var isActive = false
    var activeTint: Color = Theme.Palette.accent
    var filled = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(Theme.Font.icon)
                .foregroundStyle(foreground)
                .frame(width: Theme.Layout.roundButton, height: Theme.Layout.roundButton)
                .background(Circle().fill(background))
                .overlay {
                    if !filled { Circle().strokeBorder(Theme.Palette.hairline, lineWidth: 1) }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        // A filled button fades less when disabled, otherwise the icon gets lost.
        .opacity(isEnabled ? 1 : (filled ? 0.6 : 0.5))
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }

    private var foreground: Color {
        if filled { return Theme.Palette.onZest }
        return isActive ? activeTint : Theme.Palette.textSecondary
    }

    private var background: Color {
        if filled { return isHovered && isEnabled ? Theme.Palette.zestHover : Theme.Palette.zest }
        return isHovered && isEnabled ? Theme.Palette.hover : Theme.Palette.control
    }
}

/// A small flat icon button without a border (refresh, reply in the message header).
struct PlainIconButton: View {
    let systemImage: String
    let help: String
    var isEnabled = true
    var tint: Color = Theme.Palette.textSecondary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(Theme.Font.icon)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(FlatButtonStyle(text: tint))
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A small button with a border and text ("Try Again", "Show Images").
struct SubtleButtonStyle: ButtonStyle {
    var tint: Color = Theme.Palette.textPrimary
    var height: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Font.smallMedium)
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .frame(height: height)
            .modifier(RaisedSurface(isPressed: configuration.isPressed))
    }
}

/// The surface of a button with a border: darker under the pointer, darker still while it is down, pale when it is disabled.
struct RaisedSurface: ViewModifier {
    let isPressed: Bool
    /// The colours of the chosen one of several. nil: the button is not chosen.
    var chosen: (fill: Color, edge: Color)?
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.medium)
        content
            .background {
                ZStack {
                    shape.fill(chosen?.fill ?? (isEnabled && isHovered ? Theme.Palette.controlHover : Theme.Palette.control))
                    shape.fill(Theme.Palette.pressed).opacity(isPressed ? 1 : 0)
                }
                .motion(Motion.quick, value: isPressed)
            }
            .overlay(shape.strokeBorder(chosen?.edge ?? Theme.Palette.hairlineStrong, lineWidth: 1))
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.5)
            .motion(Motion.quick, value: isEnabled)
            .trackingHover($isHovered)
    }
}

extension View {
    /// The look of a one-line field in a bar. At rest it is flat; with the cursor in it, the reader surface with an accent
    /// border and a soft glow.
    func fieldChrome(isFocused: Bool) -> some View {
        self
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                .fill(isFocused ? Theme.Palette.canvas : Theme.Palette.field))
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.accent, lineWidth: 1)
                }
            }
            .background {
                if isFocused {
                    RoundedRectangle(cornerRadius: Theme.Radius.medium + 3)
                        .fill(Theme.Palette.accent.opacity(0.18))
                        .padding(-3)
                }
            }
            .motion(Motion.quick, value: isFocused)
    }
}

/// The main button: lime with dark text (sign-in screen).
struct AccentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Font.bodyMedium)
            .foregroundStyle(Theme.Palette.onZest)
            .padding(.horizontal, Theme.Space.l)
            .frame(height: 34)
            .modifier(LimeSurface(isPressed: configuration.isPressed))
    }
}

/// An empty state, a loading error and the like: icon, title, explanation, action.
struct StateMessage: View {
    let systemImage: String
    let title: String
    var message: String?
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: Theme.Space.s) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(Theme.Palette.textTertiary)
                .padding(.bottom, Theme.Space.xs)
                .accessibilityHidden(true)
            Text(title)
                .font(Theme.Font.bodyMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
            if let message {
                Text(message)
                    .font(Theme.Font.small)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(SubtleButtonStyle())
                    .padding(.top, Theme.Space.xs)
            }
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A column border that can be dragged with the mouse.
struct ColumnResizer: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    var color: Color = Theme.Palette.hairline
    /// The column is to the right of the border.
    var isTrailing = false

    @State private var startWidth: Double?

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = startWidth ?? width
                                startWidth = start
                                width = min(max(start + (isTrailing ? -1 : 1) * value.translation.width, range.lowerBound), range.upperBound)
                            }
                            .onEnded { _ in startWidth = nil }
                    )
            }
            .zIndex(1)
    }
}

/// An empty area that stands in for the title bar, which the window does not have: drag it to move the window,
/// double-click it to zoom.
struct WindowDragArea: View {
    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .simultaneousGesture(TapGesture(count: 2).onEnded { Self.titleBarDoubleClicked() })
            .allowsWindowActivationEvents(true)
    }

    /// What a double click on a title bar does is chosen in System Settings → Desktop & Dock.
    private static func titleBarDoubleClicked() {
        guard let window = NSApp.currentEvent?.window ?? NSApp.keyWindow, !window.styleMask.contains(.fullScreen) else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "None": break
        case "Minimize": window.performMiniaturize(nil)
        default: window.performZoom(nil)
        }
    }
}

/// A short message over the window (for example, "the action failed").
struct NoticeBanner: View {
    let text: String

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: "exclamationmark.circle")
                .font(Theme.Font.smallIcon)
                .foregroundStyle(Theme.Palette.flag)
            Text(text)
                .font(Theme.Font.smallMedium)
                .foregroundStyle(Theme.Palette.sidebarTextStrong)
                .lineLimit(2)
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.sidebarSelected))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
            .strokeBorder(Theme.Palette.sidebarHairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        .accessibilityElement(children: .combine)
    }
}

/// The place of a notice at an edge of the window. The next notice takes the place of the one that is there.
struct NoticeOverlay: View {
    let text: String?
    var edge = VerticalEdge.top

    var body: some View {
        ZStack {
            if let text { NoticeBanner(text: text).id(text).transition(.banner(from: edge)) }
        }
        .motion(Motion.standard, value: text)
    }
}

extension View {
    /// The look of a banner at the bottom of the window: dark in both themes, so lime is readable as text on it.
    func toastFrame() -> some View {
        self
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Theme.Palette.sidebarTextStrong)
            .padding(.horizontal, Theme.Space.xl)
            .frame(height: 44)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.large).fill(Theme.Palette.sidebarSelected))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large)
                .strokeBorder(Theme.Palette.sidebarHairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 18, y: 6)
    }
}

/// A turning ring: something is still on its way. The system's one takes its colour from the theme and is lost on a dark banner and
/// on lime.
struct ActivityRing: View {
    var tint = Theme.Palette.accent
    var size: CGFloat = 14

    private static let turnTime = 0.9

    var body: some View {
        TimelineView(.animation) { context in
            let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.turnTime) / Self.turnTime
            ZStack {
                Circle().stroke(tint.opacity(0.25), lineWidth: 2)
                Circle().trim(from: 0, to: 0.3).stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(turn * 360))
            }
        }
        .frame(width: size - 2, height: size - 2)
        .padding(1)
        .accessibilityHidden(true)
    }
}

/// HubSpot's own mark (the sprocket), tinted by the foreground style. It stands in for the word "HubSpot"
/// on buttons, so the labels stay short.
struct HubspotMark: View {
    var size: CGFloat = 16

    var body: some View {
        Image("HubspotMark")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
