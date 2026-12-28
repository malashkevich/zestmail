import AppKit
import ServiceManagement
import SwiftUI
import ZestCore
import ZestDesktop

struct GeneralSettingsView: View {
    @Bindable var preferences: PreferencesModel
    let loginItem: LoginItem
    let mailHandler: MailHandler
    let access: NotificationAccess
    var sessions: [MailSession] = []

    var body: some View {
        SettingsPage(.general) {
            SettingsSection("Appearance") {
                HStack(spacing: Theme.Space.l) {
                    ForEach(AppPreferences.Appearance.allCases, id: \.self) { appearance in
                        AppearanceTile(appearance: appearance, isSelected: preferences.value.appearance == appearance) {
                            preferences.value.appearance = appearance
                        }
                    }
                }
                .padding(.top, Theme.Space.s)
            }
            SettingsSection("Notifications") {
                SettingsToggle(title: "Notify about new mail", detail: "Event reminders are turned on and off in Calendar.",
                               isOn: $preferences.value.mailNotifications)
                SettingsToggle(title: "Only for important mail",
                               detail: "From VIPs and people you’ve written to, flagged, or marked important by you.",
                               isOn: $preferences.value.importantNotificationsOnly)
                    .disabled(!preferences.value.mailNotifications)
                SettingsToggle(title: "Show the unread count on the Dock icon", isOn: $preferences.value.dockBadge)
                // What macOS itself allows: with notifications turned off there, the switches above change nothing.
                SettingsRow(title: access.title, detail: access.detail,
                            detailColor: access.isProblem ? Theme.Palette.danger : Theme.Palette.textSecondary) {
                    HStack(spacing: Theme.Space.s) {
                        switch access.permission {
                        case .notAsked:
                            Button("Allow Notifications…") { Task { await access.ask() } }.settingsButton()
                        case .denied:
                            Button("Open System Settings…", action: openNotificationSettings).settingsButton()
                        case .quiet:
                            Button("Send Test") { Task { await access.sendTest() } }.settingsButton()
                            Button("Open System Settings…", action: openNotificationSettings).settingsButton()
                        case .allowed, nil:
                            Button("Send Test") { Task { await access.sendTest() } }.settingsButton()
                            Button("Notification Settings…", action: openNotificationSettings).settingsButton()
                        }
                    }
                    .disabled(access.isBusy)
                }
            }
            SenderNotificationSettings(sessions: sessions)
            // Under the notifications: the self-check of the settings knows where those are.
            SettingsSection("Default Email App") {
                SettingsRow(title: mailHandler.isThisApp ? "\(Brand.name) is your default email app" : "Open email links in \(Brand.name)",
                            detail: mailHandlerDetail, detailColor: mailHandler.error == nil ? Theme.Palette.textSecondary : Theme.Palette.danger) {
                    if !mailHandler.isThisApp {
                        if mailHandler.isChosenByHand {
                            Button("Open Mail Settings…") { mailHandler.openChooser() }.settingsButton()
                        } else {
                            Button("Make Default…") { Task { await mailHandler.makeDefault() } }
                                .settingsButton()
                                .disabled(mailHandler.isChanging)
                        }
                    }
                }
            }
            SettingsSection("Startup") {
                SettingsToggle(title: "Open \(Brand.name) at login", isOn: Binding { loginItem.isOn } set: { loginItem.setOn($0) })
                if loginItem.status == .needsApproval {
                    SettingsRow(title: "Waiting for your approval", detail: "Allow \(Brand.name) in System Settings to finish turning this on.") {
                        Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }.settingsButton()
                    }
                }
                if let error = loginItem.error {
                    Text("Couldn’t change this setting. \(error)")
                        .font(Theme.Font.small)
                        .foregroundStyle(Theme.Palette.danger)
                        .settingsRow()
                }
            }
        }
        // The senders the user adds and removes.
        .motion(Motion.layout, value: sessions.map { $0.screening.policy.rules.filter { $0.notification != nil }.map(\.key) })
        .onAppear {
            loginItem.refresh()
            mailHandler.refresh()
        }
        .task { await access.refresh() }
        // The user may be coming back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
            mailHandler.refresh()
            Task { await access.refresh() }
        }
    }

    private var mailHandlerDetail: String {
        if let error = mailHandler.error { return "Couldn’t change this setting. \(error)" }
        if mailHandler.isThisApp { return "Links to email addresses open a new message here." }
        // The sandbox does not let the app change it; the only place of this setting in macOS is in Mail.
        if mailHandler.isChosenByHand { return "macOS keeps this choice in Mail: General → Default email reader → \(Brand.name)." }
        return mailHandler.appName.map { "Now they open in \($0)." } ?? "No app is chosen for them now."
    }

    private func openNotificationSettings() { NotificationAccess.openSystemSettings() }
}

/// A small picture of the main window in one of the themes.
private struct AppearanceTile: View {
    let appearance: AppPreferences.Appearance
    let isSelected: Bool
    let choose: () -> Void

    @State private var isHovered = false

    private static let size = CGSize(width: 116, height: 72)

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
                        RoundedRectangle(cornerRadius: Theme.Radius.medium + 3)
                            .strokeBorder(isSelected ? Theme.Palette.accent : isHovered ? Theme.Palette.hairlineStrong : .clear, lineWidth: 2)
                            .motion(Motion.quick, value: isSelected)
                    }
                Text(title)
                    .font(isSelected ? Theme.Font.smallMedium : Theme.Font.small)
                    .foregroundStyle(isSelected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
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
                ForEach(0..<3, id: \.self) { index in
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
                Capsule().fill(Theme.Palette.textPrimary).frame(width: 22, height: 4)
                ForEach([28, 30, 24, 29, 18], id: \.self) { Capsule().fill(Theme.Palette.textTertiary).frame(width: $0, height: 2) }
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
