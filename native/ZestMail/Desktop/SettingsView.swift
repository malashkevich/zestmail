import AppKit
import ServiceManagement
import SwiftUI
import ZestDesktop

/// The settings window (⌘,).
struct SettingsView: View {
    let loginItem: LoginItem

    var body: some View {
        Form {
            Section {
                Toggle("Open \(Brand.name) at login", isOn: Binding { loginItem.isOn } set: { loginItem.setOn($0) })
                    .tint(Theme.Palette.accent)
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
            Section {
                LabeledContent {
                    Button("Notification Settings…", action: openNotificationSettings)
                        .buttonStyle(SubtleButtonStyle())
                } label: {
                    Text("Notifications and the unread badge")
                    Text("Banners, sound and the number on the Dock icon are set in System Settings.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.listBackground)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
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
