import SwiftUI
import ZestCore
import ZestStore

// What the sections of the settings window are made of: a page, sections with a heading, rows with thin lines between
// them, and controls in the app's own look. The controls are drawn here rather than by AppKit, so they look the same
// when the window is not the active one.

enum SettingsLayout {
    /// The same for every section: the window doesn't jump.
    static let size = CGSize(width: 860, height: 640)
    static let minSize = CGSize(width: 780, height: 480)
    static let navigationWidth: CGFloat = 200
    /// Clears the traffic lights.
    static let navigationTop: CGFloat = 52
    static let navigationRowHeight: CGFloat = 34
    static let navigationSpacing: CGFloat = 2
    /// The empty strip above a page. What scrolls goes under it.
    static let titleBarHeight: CGFloat = 40
    static let contentWidth: CGFloat = 640
    static let contentPadding: CGFloat = 36
    /// Kept free for a scroller that is always there, so that a page that scrolls is as wide as one that doesn't.
    static let scrollerWidth: CGFloat = 16
    /// Between the last row of a section and the next heading, besides the space inside the row.
    static let sectionSpacing: CGFloat = 26
    static let controlHeight: CGFloat = 28
}

// MARK: - Layout

/// One section of the window: a large title and what is under it. It scrolls when it does not fit.
struct SettingsPage<Content: View>: View {
    let pane: SettingsPane
    let content: Content

    init(_ pane: SettingsPane, @ViewBuilder content: () -> Content) {
        self.pane = pane
        self.content = content()
    }

    var body: some View {
        GeometryReader { pane in
            page(width: min(SettingsLayout.contentWidth, pane.size.width - 2 * SettingsLayout.contentPadding - SettingsLayout.scrollerWidth))
        }
    }

    private func page(width: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                Text(pane.title)
                    .font(Theme.Font.readerTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, -Theme.Space.s)
                content
            }
            .frame(width: max(width, 0), alignment: .leading)
            .padding(.leading, SettingsLayout.contentPadding)
            // On the line of the first row of the navigation.
            .padding(.top, Theme.Space.m + Theme.Space.xxs)
            .padding(.bottom, Theme.Space.xxl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// Rows under a small heading, with a thin line between each two.
struct SettingsSection<Content: View>: View {
    let title: String?
    let detail: String?
    let content: Content

    init(_ title: String? = nil, detail: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.detail = detail
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(Theme.Font.settingsHeading)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if let detail { SettingsNote(detail).padding(.top, Theme.Space.xxs) }
                Spacer().frame(height: Theme.Space.xs)
            }
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    row
                    if row.id != rows.last?.id { Hairline() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A setting: what it is on the left, its control on the right.
struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String?
    var detailColor: Color = Theme.Palette.textSecondary
    @ViewBuilder let control: Control

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: Theme.Space.xl) {
            SettingsRowLabel(title: title, detail: detail, detailColor: detailColor)
                .opacity(isEnabled ? 1 : 0.5)
            Spacer(minLength: 0)
            control
                .layoutPriority(1)
        }
        .settingsRow(hasDetail: detail != nil)
    }
}

struct SettingsRowLabel: View {
    let title: String
    var titleFont: Font = Theme.Font.body
    var detail: String?
    var detailColor: Color = Theme.Palette.textSecondary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(titleFont)
                .foregroundStyle(Theme.Palette.textPrimary)
            if let detail {
                Text(detail)
                    .font(Theme.Font.small)
                    .foregroundStyle(detailColor)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// The height of a row, also of one that is not a `SettingsRow`.
    func settingsRow(hasDetail: Bool = false) -> some View {
        self
            .padding(.vertical, Theme.Space.m)
            .frame(maxWidth: .infinity, minHeight: hasDetail ? 60 : 50, alignment: .leading)
    }
}

/// An explanation under a heading, or instead of an empty list.
struct SettingsNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Theme.Font.small)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Controls

/// A row with a switch.
struct SettingsToggle: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(title: title, detail: detail) {
            Toggle(title, isOn: $isOn)
                .toggleStyle(SettingsSwitchStyle())
                .accessibilityHint(detail ?? "")
        }
    }
}

private struct SettingsSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(configuration.isOn ? Theme.Palette.accent : Theme.Palette.hairlineStrong)
                .frame(width: 36, height: 21)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle()
                        .fill(configuration.isOn ? Theme.Palette.onAccent : Theme.Palette.switchKnob)
                        .padding(3)
                }
                .contentShape(Capsule())
                .animation(.easeOut(duration: 0.15), value: configuration.isOn)
        }
        // It fades by itself when it is disabled.
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

/// A menu with the chosen value on its button. The choices are those of a `Picker`.
struct SettingsMenu<Value: Hashable, Choices: View>: View {
    let title: String
    /// The chosen one in words.
    let value: String
    @Binding var selection: Value
    @ViewBuilder let choices: Choices

    var body: some View {
        Menu {
            Picker(title, selection: $selection) { choices }
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            HStack(spacing: Theme.Space.s) {
                Text(value).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(Theme.Font.smallIcon)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .settingsButton()
        .frame(maxWidth: 300, alignment: .trailing)
        .fixedSize()
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

extension SettingsMenu where Choices == ForEach<[Value], Value, Text> {
    /// Choices that are only words.
    init(_ title: String, selection: Binding<Value>, choices: [Value], name: @escaping (Value) -> String) {
        self.init(title: title, value: name(selection.wrappedValue), selection: selection) {
            ForEach(choices, id: \.self) { Text(name($0)) }
        }
    }
}

/// A few choices side by side.
struct SettingsSegments<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let choices: [Value]
    let name: (Value) -> String

    var body: some View {
        HStack(spacing: 0) {
            ForEach(choices, id: \.self) { choice in
                let isSelected = choice == selection
                Button { selection = choice } label: {
                    Text(name(choice))
                        .font(Theme.Font.smallMedium)
                        .foregroundStyle(isSelected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                        .padding(.horizontal, Theme.Space.m)
                        .frame(height: SettingsLayout.controlHeight - 4)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: Theme.Radius.small)
                                    .fill(Theme.Palette.segment)
                                    .shadow(color: Theme.Palette.shadow, radius: 1, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(Theme.Palette.field))
        .fixedSize()
        .accessibilityRepresentation {
            Picker(title, selection: $selection) { ForEach(choices, id: \.self) { Text(name($0)) } }
        }
    }
}

extension View {
    /// The look of a button in the settings.
    func settingsButton(tint: Color = Theme.Palette.textPrimary) -> some View {
        buttonStyle(SubtleButtonStyle(tint: tint, height: SettingsLayout.controlHeight)).modifier(DimmedWhenDisabled())
    }
}

extension View {
    /// The look of a text field and of the signature.
    func settingsField(isFocused: Bool) -> some View {
        self
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(isFocused ? Theme.Palette.canvas : Theme.Palette.listBackground))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium)
                .strokeBorder(isFocused ? Theme.Palette.accent : Theme.Palette.hairlineStrong, lineWidth: 1))
    }
}

private struct DimmedWhenDisabled: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    func body(content: Content) -> some View { content.opacity(isEnabled ? 1 : 0.5) }
}

// MARK: - Mailboxes and addresses

/// Which mailbox the settings below are about. With a single one there is nothing to choose.
struct SettingsMailboxRow: View {
    let sessions: [MailSession]
    @Binding var selection: AccountID

    var body: some View {
        if sessions.count > 1 {
            SettingsRow(title: "Mailbox") {
                SettingsMenu("Mailbox", selection: $selection, choices: sessions.map(\.accountID)) { id in
                    sessions.first { $0.accountID == id }?.name.text ?? ""
                }
            }
        }
    }
}

extension [MailSession] {
    /// The chosen mailbox, or the first one: the chosen one may have been signed out of.
    @MainActor func chosen(_ id: AccountID?) -> MailSession? { first { $0.accountID == id } ?? first }
}

/// An address that can be removed from a list.
struct SettingsAddressRow: View {
    let address: String
    /// Such as "Remove from VIPs".
    let removeHelp: String
    let remove: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            SenderAvatar(address: EmailAddress(email: address), size: 26)
            Text(address)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(address)
            Spacer(minLength: Theme.Space.s)
            PlainIconButton(systemImage: "xmark", help: "\(removeHelp): \(address)", tint: Theme.Palette.textTertiary, action: remove)
                // The icon, not the space around it, is in line with the other controls.
                .padding(.trailing, -6)
        }
        .frame(height: 46)
    }
}
