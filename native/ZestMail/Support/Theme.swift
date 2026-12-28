import AppKit
import ZestCore
import SwiftUI

// Design tokens: colors, spacing, radii, fonts. Views take values only from here. The sidebar is dark in both
// themes; the list and the reader have light and dark variants. The colors are dynamic (NSColor with a
// provider): they resolve by the appearance of the particular view, so a change of NSApp.appearance is picked
// up without a restart.
enum Theme {
    enum Palette {
        // Lime is the brand colour and it is a fill only: Compose, Send, the Inbox count. Text on it is `onZest`.
        static let zest = Color(hex: 0xCFF03A)
        static let zestHover = Color.dynamic(light: 0xC4E62D, dark: 0xDBF75A)
        static let onZest = Color(hex: 0x1A1D1A)

        // The readable sibling of lime ("leaf"): dots, progress, focus, active icons. In the dark theme lime
        // itself is readable, so it takes that job.
        static let accent = Color.dynamic(light: 0x4D8A00, dark: 0xC3EC38)
        /// Links and small emphasised text.
        static let accentText = Color.dynamic(light: 0x2F5800, dark: 0xC9EE55)
        /// The background of the selected row.
        static let accentSoft = Color.dynamic(light: 0xE2F2A2, dark: 0x35441A)
        /// A border on the selected background, a focused field.
        static let accentEdge = Color.dynamic(light: 0xCBE37A, dark: 0x4B5F26)
        /// Text on `accent` used as a fill. Prefer `zest` with `onZest` for buttons.
        static let onAccent = Color.dynamic(light: 0xFFFFFF, dark: 0x111411)

        // The sidebar: graphite in both themes, a step darker in the dark one.
        static let sidebarBackground = Color.dynamic(light: 0x141714, dark: 0x0B0D0B)
        static let sidebarHover = Color(hex: 0xFFFFFF, alpha: 0.07)
        /// Opaque: it is also the background of the notice banner.
        static let sidebarSelected = Color.dynamic(light: 0x323532, dark: 0x2A2C2A)
        static let sidebarText = Color(hex: 0xE9ECE6)
        static let sidebarTextStrong = Color(hex: 0xFFFFFF)
        static let sidebarSecondary = Color(hex: 0x9DA49C)
        static let sidebarHairline = Color(hex: 0xFFFFFF, alpha: 0.11)
        static let sidebarControl = Color(hex: 0xFFFFFF, alpha: 0.08)

        // Surfaces: the list is a step back from the reader. The inspector (HubSpot) is nearly white in the
        // light theme: grey made the colours on it look dirty.
        static let listBackground = Color.dynamic(light: 0xF5F6F3, dark: 0x151815)
        static let sectionBar = Color.dynamic(light: 0xEFF1EC, dark: 0x191C19)
        /// What the message cards lie on: dark enough for a white card to stand out without a frame.
        static let desk = Color.dynamic(light: 0xEBEEE8, dark: 0x141714)
        /// Raised fields and tiles.
        static let canvas = Color.dynamic(light: 0xFFFFFF, dark: 0x1F231F)
        /// The message surface. The dark variant matches the background of the message body from the renderer
        /// (#1f231f, ZestMime/DocumentBuilder).
        static let card = Color.dynamic(light: 0xFFFFFF, dark: 0x1F231F)
        static let inspector = Color.dynamic(light: 0xFBFCFA, dark: 0x111311)
        /// Raised things: a button, the reply dock, a popover.
        static let control = Color.dynamic(light: 0xFFFFFF, dark: 0x2A2F2A)
        /// The same button under the pointer. In the light theme it is `field`; the dark `field` is no lighter than the button.
        static let controlHover = Color.dynamic(light: 0xE6E9E3, dark: 0x393E39)
        static let field = Color.dynamic(light: 0xE6E9E3, dark: 0x2A2F2A)
        /// The chosen part of a segmented control, on `field`.
        static let segment = Color.dynamic(light: 0xFFFFFF, dark: 0x474E47)
        /// The knob of a switch that is off. On, it is `onAccent`.
        static let switchKnob = Color.dynamic(light: 0xFFFFFF, dark: 0xB9C0B7)
        static let hover = Color.dynamic(light: 0x141814, dark: 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.07)
        static let pressed = Color.dynamic(light: 0x141814, dark: 0xFFFFFF, lightAlpha: 0.11, darkAlpha: 0.12)

        /// Lies over the hours of a day outside the working ones.
        static let offHours = Color.dynamic(light: 0x141814, dark: 0x000000, lightAlpha: 0.035, darkAlpha: 0.16)

        static let textPrimary = Color.dynamic(light: 0x111411, dark: 0xF5F7F2)
        static let textSecondary = Color.dynamic(light: 0x434A43, dark: 0xB9C0B7)
        static let textTertiary = Color.dynamic(light: 0x6B726A, dark: 0x878E86)

        static let hairline = Color.dynamic(light: 0xDCDFD8, dark: 0x343A34)
        static let hairlineStrong = Color.dynamic(light: 0xC6CAC2, dark: 0x474E47)

        // Meaning, separate from the accent.
        static let flag = Color.dynamic(light: 0xD97A00, dark: 0xF0A93B)
        /// Small text with the meaning of `flag`, which is too pale for it on white.
        static let flagText = Color.dynamic(light: 0x9A5600, dark: 0xF0A93B)
        static let danger = Color.dynamic(light: 0xC9303D, dark: 0xF0717C)
        /// HubSpot's own orange, only for its mark.
        static let hubspot = Color(hex: 0xFF7A59)
        /// The button of a message that is in HubSpot: a soft fill, its edge, and text readable on it.
        static let hubspotSoft = Color.dynamic(light: 0xFFF0EB, dark: 0x3A221B)
        static let hubspotHover = Color.dynamic(light: 0xFFE4DB, dark: 0x482A20)
        static let hubspotEdge = Color.dynamic(light: 0xFFCDBE, dark: 0x6B3D2F)
        static let hubspotText = Color.dynamic(light: 0x8F3219, dark: 0xFFB9A5)
        /// The edge of a card: almost nothing in the light theme, a lit rim in the dark one, where shadows don't show.
        static let cardEdge = Color.dynamic(light: 0x141814, dark: 0xFFFFFF, lightAlpha: 0.05, darkAlpha: 0.07)
        static let shadow = Color.dynamic(light: 0x000000, dark: 0x000000, lightAlpha: 0.08, darkAlpha: 0.3)

        /// One soft family for labels (by a hash of the name): sky, violet, amber, rose, teal, lime.
        static let labelTints: [Color] = [
            Color.dynamic(light: 0x3F8FE0, dark: 0x6FB0F2), Color.dynamic(light: 0x8B6FE0, dark: 0xA994F0),
            Color.dynamic(light: 0xDD9320, dark: 0xECB04A), Color.dynamic(light: 0xDF5F7F, dark: 0xEE86A0),
            Color.dynamic(light: 0x1FA595, dark: 0x4FC9B9), Color.dynamic(light: 0x7FB516, dark: 0xB2DC3C),
        ]

        /// The same family for avatars. Opaque: a see-through tint over a grey surface turns muddy.
        static let avatarTints: [(fill: Color, text: Color)] = [
            (.dynamic(light: 0xD6E9FF, dark: 0x1D3A57), .dynamic(light: 0x1B5796, dark: 0xA9D1FB)),
            (.dynamic(light: 0xE6DEFF, dark: 0x382D5E), .dynamic(light: 0x5A3DB0, dark: 0xCDBFFF)),
            (.dynamic(light: 0xFFE9BF, dark: 0x4D3711), .dynamic(light: 0x8A5200, dark: 0xFAD083)),
            (.dynamic(light: 0xFFDCE4, dark: 0x552635), .dynamic(light: 0xA32C4D, dark: 0xFFB5C6)),
            (.dynamic(light: 0xCDF2EC, dark: 0x12443E), .dynamic(light: 0x0B675C, dark: 0x8FE5D8)),
            (.dynamic(light: 0xE3F3B4, dark: 0x35461A), .dynamic(light: 0x466A00, dark: 0xCDED79)),
        ]
    }

    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 28
    }

    enum Radius {
        static let small: CGFloat = 6
        static let medium: CGFloat = 8
        static let large: CGFloat = 12
    }

    enum Layout {
        /// The height of the top bar of each column (search, reader buttons).
        static let headerHeight: CGFloat = 52
        /// The second bar, under the top one: the subject of a conversation.
        static let secondBarHeight: CGFloat = 48
        static let roundButton: CGFloat = 28
        static let sidebarWidth: ClosedRange<Double> = 190...300
        static let sidebarDefaultWidth: Double = 228
        static let listWidth: ClosedRange<Double> = 300...540
        static let listDefaultWidth: Double = 372
        /// The message toolbar needs all of it.
        static let readerMinWidth: CGFloat = 364
        /// The HubSpot panel beside the message.
        static let crmWidth: ClosedRange<Double> = 260...640
        static let crmDefaultWidth: Double = 316
    }

    /// Fonts: small sizes, medium weights, tabular digits for times and counters.
    enum Font {
        static let sidebarRow = SwiftUI.Font.system(size: 13, weight: .medium)
        static let sidebarSection = SwiftUI.Font.system(size: 11, weight: .semibold)
        // A row has three levels: who, about what, and how it starts. Unread mail is a step heavier in the first two.
        static let rowSender = SwiftUI.Font.system(size: 13.5, weight: .bold)
        static let rowSenderRead = SwiftUI.Font.system(size: 13.5, weight: .semibold)
        static let rowSubject = SwiftUI.Font.system(size: 13, weight: .medium)
        static let rowSubjectRead = SwiftUI.Font.system(size: 13, weight: .regular)
        static let rowPreview = SwiftUI.Font.system(size: 12.5, weight: .regular)
        static let meta = SwiftUI.Font.system(size: 11.5, weight: .medium).monospacedDigit()
        static let count = SwiftUI.Font.system(size: 11.5, weight: .medium).monospacedDigit()
        static let sectionTitle = SwiftUI.Font.system(size: 12, weight: .semibold)
        static let columnTitle = SwiftUI.Font.system(size: 13, weight: .semibold)
        static let body = SwiftUI.Font.system(size: 13, weight: .regular)
        static let bodyMedium = SwiftUI.Font.system(size: 13, weight: .medium)
        static let small = SwiftUI.Font.system(size: 12, weight: .regular)
        static let smallMedium = SwiftUI.Font.system(size: 12, weight: .medium)
        static let caption = SwiftUI.Font.system(size: 11, weight: .medium)
        static let conversationTitle = SwiftUI.Font.system(size: 16, weight: .semibold)
        static let readerTitle = SwiftUI.Font.system(size: 23, weight: .semibold)
        /// A heading in the settings window.
        static let settingsHeading = SwiftUI.Font.system(size: 14, weight: .semibold)
        static let icon = SwiftUI.Font.system(size: 12.5, weight: .medium)
        static let smallIcon = SwiftUI.Font.system(size: 10.5, weight: .semibold)
    }

    /// The tint of a system container's icon: one muted colour for all roles. The sidebar paints the icon of
    /// the selected row with `Palette.zest`.
    static func tint(for role: MailboxRole) -> Color {
        Palette.sidebarSecondary
    }

    /// A stable tint for a string (label name, sender address).
    static func tint(forName name: String) -> Color {
        Palette.labelTints[index(forName: name, count: Palette.labelTints.count)]
    }

    static func avatarTint(forName name: String) -> (fill: Color, text: Color) {
        Palette.avatarTints[index(forName: name, count: Palette.avatarTints.count)]
    }

    private static func index(forName name: String, count: Int) -> Int {
        // djb2: hashValue in Swift is random between launches, and the color must be constant.
        var hash: UInt32 = 5381
        for scalar in name.lowercased().unicodeScalars { hash = (hash &<< 5) &+ hash &+ scalar.value }
        return Int(hash % UInt32(count))
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(nsColor: NSColor(hex: hex, alpha: alpha))
    }

    /// A color with a light and a dark variant.
    static func dynamic(light: UInt32, dark: UInt32, lightAlpha: Double = 1, darkAlpha: Double = 1) -> Color {
        Color(nsColor: NSColor.dynamic(light: light, dark: dark, lightAlpha: lightAlpha, darkAlpha: darkAlpha))
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func dynamic(light: UInt32, dark: UInt32, lightAlpha: Double = 1, darkAlpha: Double = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha)
                : NSColor(hex: light, alpha: lightAlpha)
        }
    }

    /// The message card background for WKWebView (the same as Theme.Palette.card).
    static let readerCard = NSColor.dynamic(light: 0xFFFFFF, dark: 0x1F231F)
}

extension MailboxNode {
    /// The tint of a row's icon: a role has its own color, a label goes by name, a folder is neutral.
    var tint: Color {
        if let role { return Theme.tint(for: role) }
        return kind == .labels ? Theme.tint(forName: title) : Theme.Palette.sidebarSecondary
    }
}
