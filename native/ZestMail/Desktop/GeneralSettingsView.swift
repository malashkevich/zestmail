import AppKit
import ServiceManagement
import SwiftUI
import ZestCore
import ZestDesktop

struct GeneralSettingsView: View {
    @Bindable var preferences: PreferencesModel
    let loginItem: LoginItem

    var body: some View {
        Form {
            Section("Appearance") {
                HStack(spacing: Theme.Space.l) {
                    ForEach(AppPreferences.Appearance.allCases, id: \.self) { appearance in
                        AppearanceTile(appearance: appearance, isSelected: preferences.value.appearance == appearance) {
                            preferences.value.appearance = appearance
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Space.xs)
            }
            Section("Notifications") {
                Toggle(isOn: $preferences.value.mailNotifications) {
                    Text("Notify about new mail")
                    Text("Event reminders are turned on and off in Calendar.")
                }
                Toggle(isOn: $preferences.value.importantNotificationsOnly) {
                    Text("Only for important mail")
                    Text("Mail that Smart Inbox puts in Important, such as from VIPs and people you’ve written to.")
                }
                .disabled(!preferences.value.mailNotifications)
                Toggle("Show the unread count on the Dock icon", isOn: $preferences.value.dockBadge)
                LabeledContent {
                    Button("Notification Settings…", action: openNotificationSettings)
                        .buttonStyle(SubtleButtonStyle())
                } label: {
                    Text("Banners and sound")
                    Text("How notifications look is set in System Settings.")
                }
            }
            Section("Startup") {
                Toggle("Open \(Brand.name) at login", isOn: Binding { loginItem.isOn } set: { loginItem.setOn($0) })
                if loginItem.status == .needsApproval {
                    LabeledContent {
                        Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                            .buttonStyle(SubtleButtonStyle())
                    } label: {
                        Text("Allow \(Brand.name) in System Settings to finish turning this on.")
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                if let error = loginItem.error {
                    Text("Couldn’t change this setting. \(error)")
                        .foregroundStyle(Theme.Palette.danger)
                }
            }
        }
        .settingsForm()
        .onAppear { loginItem.refresh() }
        // The user may be coming back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
    }

    private func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// A small picture of the main window in one of the themes.
private struct AppearanceTile: View {
    let appearance: AppPreferences.Appearance
    let isSelected: Bool
    let choose: () -> Void

    private static let size = CGSize(width: 132, height: 84)

    private var title: String {
        switch appearance {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var body: some View {
        Button(action: choose) {
            VStack(spacing: Theme.Space.s) {
                picture
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.medium))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
                    .padding(3)
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: Theme.Radius.medium + 3).strokeBorder(Theme.Palette.accent, lineWidth: 2)
                        }
                    }
                Text(title)
                    .font(isSelected ? Theme.Font.bodyMedium : Theme.Font.body)
                    .foregroundStyle(isSelected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var picture: some View {
        switch appearance {
        case .light: window(.light)
        case .dark: window(.dark)
        case .system:
            // The list light, the message dark.
            window(.light).overlay(alignment: .trailing) {
                window(.dark)
                    .frame(width: Self.size.width - 74, alignment: .trailing)
                    .clipped()
            }
        }
    }

    private func window(_ scheme: ColorScheme) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(Theme.Palette.zest).frame(width: 18, height: 5)
                ForEach(0..<3, id: \.self) { _ in Capsule().fill(Theme.Palette.sidebarSecondary.opacity(0.6)).frame(width: 20, height: 3) }
                Spacer(minLength: 0)
            }
            .padding(6)
            .frame(width: 32, alignment: .leading)
            .background(Theme.Palette.sidebarBackground)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(0..<4, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 3) {
                        Capsule().fill(Theme.Palette.textPrimary).frame(width: 20, height: 3)
                        Capsule().fill(Theme.Palette.textTertiary).frame(width: 27, height: 2)
                    }
                    .padding(3)
                    .frame(width: 36, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 3).fill(index == 0 ? Theme.Palette.accentSoft : .clear))
                }
                Spacer(minLength: 0)
            }
            .padding(3)
            .background(Theme.Palette.listBackground)
            VStack(alignment: .leading, spacing: 4) {
                Capsule().fill(Theme.Palette.textPrimary).frame(width: 30, height: 4)
                ForEach([38, 42, 34, 40, 24], id: \.self) { Capsule().fill(Theme.Palette.textTertiary).frame(width: $0, height: 2) }
                Spacer(minLength: 0)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Palette.card)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.colorScheme, scheme)
    }
}
