import Foundation
import Testing
import ZestCore
@testable import ZestSearch


@Suite("mail people") struct MailPeopleTests {
    @Test("recognizes both parts of a Cyrillic query with a soft Latin c")
    func softC() {
        let people = buildMailPeople(contacts: [SavedContact(name: "Sarah Spence", emails: ["s@example.org"])], owner: me)
        #expect(suggestMailPeople(people, query: "Сара Спенс") == [EmailAddress(name: "Sarah Spence", email: "s@example.org")])
        #expect(suggestMailPeople(people, query: "Сара Спенс договор") == [])
    }

    @Test("keeps saved names, deduplicates addresses and returns only draft fields")
    func savedNames() {
        var sent = letter(from: me, to: "")
        sent.to = [EmailAddress(name: "E", email: "EVA@example.org")]
        let people = buildMailPeople(
            contacts: [SavedContact(name: "Éva Kovács", emails: [" eva@example.org ", "eva@work.org", ""])],
            messages: [sent], owner: me)
        #expect(suggestMailPeople(people, query: " KOV ev ") == [
            EmailAddress(name: "Éva Kovács", email: "eva@example.org"),
            EmailAddress(name: "Éva Kovács", email: "eva@work.org"),
        ])
        #expect(suggestMailPeople(people, query: "eva@wo").count == 1)
        #expect(suggestMailPeople(people, query: "ova") == [])
        #expect(suggestMailPeople(people, query: " ") == [])
    }

    @Test("matches punctuation in names and keeps tied names distinct in a stable order")
    func punctuation() {
        let people = buildMailPeople(
            contacts: [SavedContact(name: "Jean-Luc Picard", emails: ["b@example.org", "a@example.org"])], owner: me)
        #expect(emails(suggestMailPeople(people, query: "Jean-L")) == ["a@example.org", "b@example.org"])
        #expect(suggestMailPeople(people, query: "luc pic").count == 2)
    }

    @Test("retains self for composition and shows self only for the full email")
    func ownAddress() {
        let people = buildMailPeople(contacts: [SavedContact(name: "Me", emails: [me])],
                                     messages: [letter(from: me, to: "x@test.org")], owner: me)
        #expect(people.first?.email == me)
        #expect(suggestMailPeople(people, query: "me") == [])
        #expect(suggestMailPeople(people, query: "me@ex") == [])
        #expect(suggestMailPeople(people, query: "ME@example.org") == [EmailAddress(name: "Me", email: me)])
    }

    @Test("puts exact names and addresses ahead of familiar prefixes")
    func exactFirst() {
        let regular = "anna@example.org.uk"
        let people = buildMailPeople(contacts: [
            SavedContact(name: "Анна", emails: ["anna@example.org"]),
            SavedContact(name: "Анна Мирова", emails: [regular]),
        ], messages: [letter(from: regular, to: me), letter(from: me, to: regular)], owner: me)
        #expect(suggestMailPeople(people, query: "анна").first?.email == "anna@example.org")
        #expect(suggestMailPeople(people, query: "anna@example.org").first?.email == "anna@example.org")
        #expect(suggestMailPeople(people, query: "мир").first?.email == regular)
    }

    @Test("prefers mutual then recent outbound mail, without treating co-recipients as sent")
    func history() {
        let history = [
            letter(from: "sam-a@test.org", to: me), letter(from: me, to: "sam-a@test.org"),
            letter(from: me, to: "sam-b@test.org", "2026-03-01"), letter(from: me, to: "sam-c@test.org", "2026-02-01"),
            letter(from: "sam-d@test.org", to: "sam-e@test.org", "2026-04-01"),
        ]
        let people = buildMailPeople(messages: history, owner: me)
        #expect(emails(suggestMailPeople(people, query: "sam")) == ["sam-a@test.org", "sam-b@test.org", "sam-c@test.org"])
        #expect(suggestMailPeople(people, query: "sam-e").count == 1)
        #expect(suggestMailPeople(buildMailPeople(owner: me), query: "sam") == [])
    }

    @Test("puts contacts and frequent correspondents ahead of a stranger written to once, and joins one address into one person")
    func contactsAndHistory() {
        let history = [letter(from: me, to: "kim-once@test.org", "2026-04-01")]
            + (1...3).map { letter(from: me, to: "kim-often@test.org", "2026-01-0\($0)") }
            + [letter(from: "kim-news@test.org", to: me, "2026-05-01")]
        let contacts = [SavedContact(name: "Collected", emails: ["KIM-saved@test.org"], isCollected: true),
                        SavedContact(name: "Kim Saved", emails: ["kim-saved@test.org"]),
                        SavedContact(name: "", emails: ["kim-auto@test.org"], isCollected: true)]
        let people = buildMailPeople(contacts: contacts, messages: history, owner: me)
        #expect(emails(suggestMailPeople(people, query: "kim")) == ["kim-often@test.org", "kim-saved@test.org", "kim-once@test.org"])
        let saved = people.filter { $0.key == "kim-saved@test.org" }
        #expect(saved.count == 1 && saved[0].name == "Kim Saved" && saved[0].isSaved)
        #expect(people.first { $0.key == "kim-auto@test.org" }?.isSaved == false)
    }

    @Test("includes a cc-only contact without giving them direct correspondence credit")
    func copyOnly() {
        var message = letter(from: me, to: "b@example.org")
        message.cc = [EmailAddress(name: "Алексей", email: "a@example.org")]
        let people = buildMailPeople(messages: [message], owner: me)
        #expect(suggestMailPeople(people, query: "Alexey").first?.email == "a@example.org")
        #expect(people.first { $0.email == "a@example.org" }?.sent == 0)
    }
}

@Suite("name fallback") struct NameFallbackTests {
    let people = buildMailPeople(contacts: [
        SavedContact(name: "Анна Мирова", emails: ["a@example.org"]),
        SavedContact(name: "Victor", emails: ["v@example.org"]),
        SavedContact(name: "", emails: ["anna@example.org"]),
    ], owner: me)

    @Test("tries transliterated prefixes in either direction when literal matches are absent")
    func transliteration() {
        #expect(suggestMailPeople(people, query: "anna mir").first?.email == "a@example.org")
        #expect(suggestMailPeople(people, query: "викт").first?.email == "v@example.org")
        #expect(emails(suggestMailPeople(people, query: "anna")) == ["anna@example.org"])
    }

    @Test("limits typo correction to names and one edit")
    func typos() {
        for query in ["Victoor", "Victr", "Vicotr", "Viktor"] {
            #expect(suggestMailPeople(people, query: query).first?.name == "Victor")
        }
        for query in ["Vixxar", "vicotr@example.org", "anna@exampel", "анн@"] {
            #expect(suggestMailPeople(people, query: query) == [])
        }
    }

    @Test(arguments: [
        ("алексей", "aleksei"), ("alexey", "aleksei"), ("spence", "spense"), ("victor", "viktor"),
        ("щукина", "shchukina"), ("игорь", "igor"), ("chen", "chen"), ("accent", "acsent"),
    ])
    func romanization(_ name: String, _ expected: String) {
        #expect(NameFolding.romanize(NameFolding.fold(name)) == expected)
    }
}
