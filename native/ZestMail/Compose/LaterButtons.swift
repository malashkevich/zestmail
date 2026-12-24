import SwiftUI
import ZestCore
import ZestStore

/// The arrow of the Send button: choosing when the message goes out.
struct SendLaterButton: View {
    let model: ComposeModel
    let send: (Date) -> Void
    @State private var isOpen = false

    var body: some View {
        Button { isOpen = true } label: {
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
        }
        .buttonStyle(ZestButtonStyle(inset: 8))
        .help("Send Later")
        .accessibilityLabel("Send Later")
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            let times = LaterTimes(model.preferences)
            LaterPickerView(prompt: "Send at…", choices: times.sendChoices(), times: times,
                            note: "Goes out while \(Brand.name) is running. Until then it waits in Scheduled and in your drafts.",
                            choose: { isOpen = false; send($0) }, cancel: { isOpen = false })
        }
    }
}

/// "Remind me if nobody replies", next to Send. The period counts from the moment the message goes out.
struct ReminderButton: View {
    let model: ComposeModel
    @State private var isOpen = false

    var body: some View {
        ComposeToolButton(systemImage: model.reminder == nil ? "bell" : "bell.fill", help: help, isOn: model.reminder != nil) { isOpen = true }
            .popover(isPresented: $isOpen, arrowEdge: .top) {
                let times = LaterTimes(model.preferences), usual = model.preferences.value.reminderDays
                let choices = times.reminderChoices(usual: usual)
                LaterPickerView(prompt: "Remind if no reply…", choices: choices, times: times,
                                extra: model.reminder == nil ? nil : ("Don’t Remind", "bell.slash", { isOpen = false; model.reminder = nil }),
                                choose: { date in
                                    isOpen = false
                                    let index = choices.firstIndex { $0.date == date }
                                    model.reminder = index.map { .days(AppPreferences.reminderPeriods[$0]) } ?? .date(date)
                                }, cancel: { isOpen = false },
                                initial: AppPreferences.reminderPeriods.firstIndex(of: usual) ?? 0)
            }
    }

    private var help: String {
        switch model.reminder {
        case nil: "Remind If No Reply"
        case let .days(count): "Will remind \(LaterTimes.period(count).lowercased()) if nobody replies"
        case let .date(date): "Will remind \(MailFormat.laterDate(date)) if nobody replies"
        }
    }
}
