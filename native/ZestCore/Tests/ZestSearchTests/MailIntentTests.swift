import Testing
import ZestCore
@testable import ZestSearch


private let person = EmailAddress(name: "Sarah Spence", email: "sarah@example.org")
private let contact = SavedContact(name: "Sarah Spence", emails: ["sarah@example.org"])
private let people = buildMailPeople(contacts: [contact], owner: me)

@Suite("mail search intent") struct MailIntentTests {
    @Test("recognizes full names across scripts while preserving topic case")
    func fullNames() {
        for name in ["Sarah Spence", "  SARAH  SPENCE", "Сара Спенс"] {
            #expect(detectMailIntent(people, query: name) == MailIntent(person: person, rest: ""))
            #expect(detectMailIntent(people, query: name + " Invoice #42") == MailIntent(person: person, rest: "Invoice #42"))
        }
    }

    @Test("recognizes exact addresses independently of the local contacts")
    func addresses() {
        #expect(detectMailIntent(people, query: "SARAH@example.org invoice") == MailIntent(person: person, rest: "invoice"))
        #expect(detectMailIntent([], query: "a+b@example.org")?.person.email == "a+b@example.org")
        for input in ["from:sarah@example.org", "sarah@exam", "sarah@example.org,"] {
            #expect(detectMailIntent(people, query: input) == nil)
        }
    }

    @Test("accepts a trusted unique first name plus topic but leaves partial names and plain text alone")
    func firstName() {
        #expect(detectMailIntent(people, query: "sarah invoice") == MailIntent(person: person, rest: "invoice"))
        for query in ["", "Sarah", "Sarah Spen", "Sara Spence", "invoice Sarah", "\"Sarah Spence\""] {
            #expect(detectMailIntent(people, query: query) == nil)
        }
    }

    @Test("checks all addresses, including duplicate contacts beyond the suggestion limit")
    func ambiguity() {
        let many = buildMailPeople(
            contacts: [SavedContact(name: contact.name, emails: ["a", "b", "c", "d"].map { $0 + "@example.org" })], owner: me)
        #expect(detectMailIntent(many, query: "Sarah Spence") == nil)
        #expect(detectMailIntent(many, query: "Сара Спенс") == nil)
        let other = buildMailPeople(contacts: [contact, SavedContact(name: "Sarah Smith", emails: ["b@example.org"])], owner: me)
        #expect(detectMailIntent(other, query: "Sarah invoice") == nil)
        #expect(detectMailIntent(other, query: "Sarah Spence") == MailIntent(person: person, rest: ""))
    }

    @Test("does not interpret service names or a sender-only first name as a person filter")
    func serviceNames() {
        let incoming = SearchableMessage(id: RemoteMessageID("1"), from: [person], to: [EmailAddress(email: me)],
                                         date: date("2026-01-01"))
        let directory = buildMailPeople(contacts: [SavedContact(name: "Project Scope", emails: ["team@example.org"])],
                                        messages: [incoming], owner: me)
        #expect(detectMailIntent(directory, query: "project scope") == nil)
        #expect(detectMailIntent(directory, query: "Sarah invoice") == nil)
        #expect(detectMailIntent(directory, query: "Sarah Spence") == MailIntent(person: person, rest: ""))
    }
}
