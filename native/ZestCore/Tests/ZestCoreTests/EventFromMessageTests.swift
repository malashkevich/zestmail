import Foundation
import Testing
import ZestCore

struct EventFromMessageTests {
    private let time = EventTime.timed(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 3600), timeZone: "UTC")

    private func title(_ subject: String) -> String { EventDraft(subject: subject, from: [], to: [], own: [], time: time).title }

    @Test func prefixesAreStripped() {
        for subject in ["Budget", "Re: Budget", "RE: Fwd: Budget", "fw:Budget", "Re[2]: Budget", "Отв: Budget", "Пер: НА: Budget", "  Re :  Budget "] {
            #expect(title(subject) == "Budget", "\(subject)")
        }
        #expect(title("Q4: plan") == "Q4: plan" && title("Re: Q4: plan") == "Q4: plan" && title("Rebate: news") == "Rebate: news")
        #expect(title("Re:") == "" && title("") == "")
    }

    @Test func everyoneButTheOwnerAndTheMachinesIsInvited() {
        let maya = EmailAddress(name: "Maya Chen", email: "maya@northwind.example"), jonas = EmailAddress(name: "", email: "jonas@northwind.example")
        let draft = EventDraft(subject: "Plan", from: [maya], to: [EmailAddress(name: "Me", email: "Me@example.com"), jonas],
                               cc: [EmailAddress(email: "MAYA@northwind.example"), EmailAddress(email: "alias@example.com"), EmailAddress(email: "no-reply@library.example"),
                                    EmailAddress(email: "billing.noreply+7@shop.example"), EmailAddress(email: "Mailer-Daemon@shop.example"),
                                    EmailAddress(email: "undisclosed-recipients")],
                               own: ["me@example.com", "Alias@example.com"], time: time)
        #expect(draft.attendees == [EventAttendee(email: maya.email, name: "Maya Chen"), EventAttendee(email: jonas.email)])
        #expect(draft.time == time && draft.notes == nil && draft.location == nil && draft.reminders == .calendarDefault)
    }
}
