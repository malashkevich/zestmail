import SwiftUI
import ZestCore
import ZestStore

struct ComposingSettingsView: View {
    @Bindable var preferences: PreferencesModel
    let sessions: [MailSession]
    let contacts: ContactsModel?

    @State private var mailbox: AccountID?

    var body: some View {
        SettingsPage(.composing) {
            SettingsSection("Sending") {
                SettingsRow(title: "Undo Send", detail: "How long a message waits before it goes out.") {
                    SettingsMenu("Undo Send", selection: $preferences.value.undoSendDelay, choices: AppPreferences.undoSendDelays) { "\($0) seconds" }
                }
                SettingsRow(title: "The R key", detail: "The A key does the other one.") {
                    SettingsMenu("The R key", selection: $preferences.value.replyKey, choices: [.sender, .everyone]) {
                        $0 == .sender ? "Reply" : "Reply All"
                    }
                }
                SettingsToggle(title: "Archive after replying", detail: preferences.value.sendsAndArchives
                                   ? "⌘⏎ sends a reply and archives the conversation. ⇧⌘⏎ only sends."
                                   : "⌘⏎ only sends a reply. ⇧⌘⏎ sends and archives the conversation.",
                               isOn: $preferences.value.sendsAndArchives)
            }
            SettingsSection("Snooze, Reminders and Send Later",
                            detail: "These work while \(Brand.name) is running. What was missed is caught up with when you open it.") {
                SettingsRow(title: "Morning", detail: "The time of “Tomorrow Morning”, “Next Week” and any day you type without a time.") {
                    SettingsMenu("Morning", selection: $preferences.value.morningHour, choices: AppPreferences.morningHours) { Self.hour($0) }
                }
                SettingsRow(title: "Weekend starts on") {
                    SettingsSegments(title: "Weekend starts on", selection: $preferences.value.weekendDay, choices: [7, 1]) { $0 == 7 ? "Saturday" : "Sunday" }
                }
                SettingsRow(title: "Remind if no reply", detail: "The period offered first. Others are one click away.") {
                    SettingsMenu("Remind if no reply", selection: $preferences.value.reminderDays, choices: AppPreferences.reminderPeriods) {
                        $0 == 1 ? "After 1 day" : $0 == 7 ? "After 1 week" : "After \($0) days"
                    }
                }
                SettingsRow(title: "Late scheduled messages", detail: "If a message could not go out in time, ask before sending it.") {
                    SettingsMenu("Late scheduled messages", selection: $preferences.value.lateSendLimit, choices: AppPreferences.lateSendLimits) {
                        switch $0 {
                        case 0: "Always send"
                        case ..<60: "Ask after \($0) minutes"
                        case 60: "Ask after 1 hour"
                        case 1440: "Ask after 1 day"
                        default: "Ask after \($0 / 60) hours"
                        }
                    }
                }
            }
            if let session = sessions.chosen(mailbox) {
                let isOnServer = contacts?.serverSenders[session.accountID]
                SettingsSection("Addresses", detail: note(isOnServer)) {
                    SettingsMailboxRow(sessions: sessions, selection: Binding { session.accountID } set: { mailbox = $0 })
                    SenderSettingsRows(session: session, isOnServer: isOnServer)
                        .id(session.id)
                }
                SettingsSection("Signatures", detail: "Added to new messages. In a message you can change it, choose another one or remove it.") {
                    SignatureSettingsRows(session: session)
                        .id(session.id)
                    SettingsToggle(title: "Add to replies and forwards", isOn: $preferences.value.signsReplies)
                }
            }
        }
    }

    private static func hour(_ hour: Int) -> String {
        (Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()).formatted(date: .omitted, time: .shortened)
    }

    private func note(_ isOnServer: Bool?) -> String {
        switch isOnServer {
        case true?: "A reply goes out from the address the message came to. The addresses and the default one are set up in the mailbox on the web. A name you change here is used instead of the one set there; an empty one brings it back."
        case false?: "A reply goes out from the address the message came to. A new message goes out from the default one."
        case nil: "Sign in again to change the addresses."
        }
    }
}
