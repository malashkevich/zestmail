import SwiftUI

/// The place of the palette in the window. It is there with the key that opened it, the panel only settles; it takes keys and clicks
/// from the first frame, and none on its way out.
struct PaletteOverlay: View {
    let palette: PaletteModel

    var body: some View {
        ZStack {
            if palette.isOpen { PaletteView(palette: palette).id(palette.opening).transition(.opacity) }
        }
        .motion(Motion.quick, value: palette.isOpen)
        .allowsHitTesting(palette.isOpen)
    }
}

/// ⌘K: a panel over the main window. Its field takes the keys while it is open.
struct PaletteView: View {
    @Bindable var palette: PaletteModel
    @FocusState private var isFocused: Bool

    private static let width: CGFloat = 580, rowHeight: CGFloat = 34, headerHeight: CGFloat = 26, listHeight: CGFloat = 392

    var body: some View {
        ZStack(alignment: .top) {
            // A click outside closes it.
            Color.black.opacity(0.18)
                .contentShape(Rectangle())
                .onTapGesture { palette.close() }
                .accessibilityHidden(true)
            panel
                .padding(.top, 88)
                .padding(.horizontal, Theme.Space.xl)
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.m) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.Palette.textTertiary)
                TextField("Command", text: $palette.query,
                          prompt: Text("Type a command, a mailbox or a name").foregroundStyle(Theme.Palette.textTertiary))
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .focused($isFocused)
                    .onKeyPress(.downArrow, phases: [.down, .repeat]) { _ in palette.moveHighlight(1); return .handled }
                    .onKeyPress(.upArrow, phases: [.down, .repeat]) { _ in palette.moveHighlight(-1); return .handled }
                    .onKeyPress(.escape) { palette.close(); return .handled }
                    .onKeyPress(keys: [.return], phases: .down) { _ in palette.submit(); return .handled }
            }
            .padding(.horizontal, Theme.Space.l)
            .frame(height: 50)
            Hairline()
            results
        }
        .frame(maxWidth: Self.width)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.large).fill(Theme.Palette.control))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 28, y: 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command Palette")
        .accessibilityAddTraits(.isModal)
        .onAppear { isFocused = true }
    }

    private var results: some View {
        let count = palette.sections.reduce(0) { $0 + $1.items.count }
        let height = CGFloat(count) * Self.rowHeight + CGFloat(palette.sections.count) * Self.headerHeight + 12
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(palette.sections) { section in
                        Text(section.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .padding(.horizontal, 10)
                            .frame(height: Self.headerHeight, alignment: .bottomLeading)
                            .padding(.bottom, 0)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(section.items) { row($0).id($0.id) }
                    }
                }
                .padding(6)
            }
            .frame(height: min(height, Self.listHeight))
            .onChange(of: palette.keyMoves) { if let id = palette.highlightedID { proxy.scrollTo(id) } }
            .onChange(of: palette.query) { if let id = palette.sections.first?.items.first?.id { proxy.scrollTo(id, anchor: .bottom) } }
        }
    }

    private func row(_ item: PaletteModel.Item) -> some View {
        let isHighlighted = item.id == palette.highlightedID
        return Button { palette.choose(item) } label: {
            HStack(spacing: Theme.Space.m) {
                Image(systemName: item.icon)
                    .font(Theme.Font.icon)
                    .foregroundStyle(isHighlighted ? Theme.Palette.accentText : Theme.Palette.textSecondary)
                    .frame(width: 18)
                Text(item.title)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let detail = item.detail {
                    Text(detail).font(Theme.Font.small).foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
                }
                Spacer(minLength: Theme.Space.s)
                HStack(spacing: Theme.Space.xs) {
                    ForEach(item.keys, id: \.self) { KeyCap(text: $0) }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: Self.rowHeight)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium).fill(isHighlighted ? Theme.Palette.accentSoft : .clear)
                .pointerMotion(Motion.quick, value: isHighlighted))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .opacity(item.isEnabled ? 1 : 0.45)
        .onContinuousHover { if case .active = $0 { palette.pointerEntered(item) } }
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }
}

/// A key as it looks in the palette and in the settings.
struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 22)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(Theme.Palette.listBackground))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
            .fixedSize()
    }
}
