import SwiftUI

/// The sign-in screen: the same graphite as the sidebar, in both themes.
struct SignInView: View {
    let model: AppModel

    var body: some View {
        // The form with server settings can be taller than the smallest window.
        GeometryReader { window in
            ScrollView {
                content
                    .frame(maxWidth: .infinity, minHeight: window.size.height)
                    .background { WindowDragArea() }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Theme.Palette.sidebarBackground)
        .environment(\.colorScheme, .dark)
    }

    private var content: some View {
        VStack(spacing: 0) {
            BrandMark()
                .padding(.bottom, Theme.Space.l)
            Text(Brand.name)
                .font(.system(size: 24, weight: .semibold))
                .tracking(-0.4)
                .foregroundStyle(Theme.Palette.sidebarTextStrong)
            Text(Brand.tagline)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.sidebarSecondary)
                .padding(.top, Theme.Space.xs)
                .padding(.bottom, Theme.Space.xxl)

            AccountSignInSteps(signIn: model.signIn) { model.signIn.reset() }
                .frame(maxWidth: 360)
                .frame(minHeight: 96, alignment: .top)
        }
        .padding(40)
    }
}

/// The app mark: a lime rounded square with a dark envelope.
private struct BrandMark: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(Theme.Palette.zest)
            .frame(width: 52, height: 52)
            .overlay {
                Image(systemName: "envelope")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Theme.Palette.onZest)
            }
            .accessibilityHidden(true)
    }
}
