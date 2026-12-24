import Testing
import ZestCore
import ZestDesktop

@Suite struct NotificationChoiceTests {
    private let rules = SenderDecisions<SenderNotification>([
        SenderKey(rawValue: "@example.com")!: .never, SenderKey(rawValue: "ann@example.com")!: .always, SenderKey(rawValue: "@loud.example")!: .always])

    @Test(arguments: [("ann@example.com", NotificationChoice.Verdict.yes, NotificationChoice.Verdict.yes), ("Bob@Example.com", .no, .no),
                      ("x@mail.loud.example", .yes, .yes), ("x@example.org", .yes, .ifImportant)])
    func aSenderIsStrongerThanTheSettings(_ sender: String, all: NotificationChoice.Verdict, important: NotificationChoice.Verdict) {
        let address = EmailAddress(email: sender)
        #expect(NotificationChoice(isOn: true, onlyImportant: false, senders: rules).verdict(on: address) == all)
        #expect(NotificationChoice(isOn: true, onlyImportant: true, senders: rules).verdict(on: address) == important)
        // The main switch is stronger than everything.
        #expect(NotificationChoice(isOn: false, onlyImportant: false, senders: rules).verdict(on: address) == .no)
    }

    @Test func withoutASender() {
        #expect(NotificationChoice(isOn: true, onlyImportant: true, senders: rules).verdict(on: nil) == .ifImportant)
    }
}
