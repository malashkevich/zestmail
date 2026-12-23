import Foundation
import Testing
import ZestCore
@testable import ZestSearch


private let anna = EmailAddress(name: "Anna", email: "anna@example.org")

private func mail(_ id: Int, folder: String = "INBOX", subject: String = "Re: Contract", preview: String = "",
                  from: EmailAddress = EmailAddress(email: "bob@example.org"), to: [EmailAddress] = [],
                  cc: [EmailAddress] = [], thread: String? = nil, hasMessageID: Bool = true,
                  inReplyTo: String? = nil, references: [String] = []) -> SearchableMessage {
    SearchableMessage(id: rowID(folder, nil, "\(id)"), threadID: thread.map { RemoteThreadID($0) },
                      rfcMessageID: hasMessageID ? "<\(id)@test.org>" : nil, inReplyTo: inReplyTo, references: references,
                      mailboxIDs: [RemoteMailboxID(folder)], from: [from], to: to, cc: cc,
                      subject: subject, preview: preview, date: january(id))
}

@Suite("search results within one account") struct SearchThreadsTests {
    @Test("replaces five stale label copies with one ten-message conversation in either order")
    func staleCopies() {
        let cached = (1...5).map { mail($0, folder: "Sent", to: [anna]) }
        let fresh = (1...10).map { mail($0, folder: "[Gmail]/All Mail", to: [anna], thread: "conversation") }
        for messages in [cached + fresh, fresh + cached] {
            let rows = searchThreads(messages, terms: [], participant: anna.email)
            #expect(rows.count == 1)
            #expect(rows.first?.matches == fresh.reversed())
        }
    }

    @Test("joins replies in either order and opens the matching original over twenty newer replies")
    func matchingOriginal() {
        let original = mail(1, subject: "Contract")
        let messages = (0..<20).map { mail($0 + 2, inReplyTo: "\($0 + 1)@test.org") }.reversed() + [original]
        let rows = searchThreads(messages, terms: ["contract"])
        #expect(rows.count == 1)
        #expect(rows.first?.message == original)
        #expect(rows.first?.matches.count == 21)
        #expect(searchThreads(messages, terms: ["contract"], order: .newest).first?.message == messages[0])
    }

    @Test("connects absent ancestors and cycles, deduplicates copies and never groups by subject")
    func ancestors() {
        let messages = [
            mail(1, references: ["<missing@org>", "2@test.org"]),
            mail(2, inReplyTo: "<1@test.org>"),
            mail(3, references: ["missing@org"]),
            mail(3, folder: "Archive"),
            mail(4), mail(5),
        ]
        #expect(searchThreads(messages, terms: []).map(\.matches.count) == [1, 1, 3])
    }

    @Test("honors provider threads and keeps independent folder UIDs without headers")
    func providerThreads() {
        let messages = [
            mail(1, thread: "t1"), mail(2, thread: "t1"),
            mail(3, thread: "t2", references: ["1@test.org"]),
            mail(4, hasMessageID: false), mail(4, folder: "Sent", hasMessageID: false),
        ]
        #expect(searchThreads(messages, terms: [], order: .newest).map(\.matches.count) == [1, 1, 1, 2])
    }

    @Test("shows only three top threads followed by date and keeps deep body hits")
    func topThree() {
        let messages = [
            mail(1, subject: "Contract"), mail(2), mail(3), mail(4),
            mail(5, subject: "", preview: "contract"), mail(6, subject: ""),
        ]
        let rows = searchThreads(messages, terms: ["contract"])
        #expect(rows.map { number($0.message) } == ["1", "4", "3", "6", "5", "2"])
        #expect(rows.filter(\.isTop).count == 3)
        let sorted = searchThreads(messages, terms: ["contract"], order: .newest)
        #expect(number(sorted.first?.message) == "6")
        #expect(sorted.filter(\.isTop).isEmpty)
    }

    @Test("matches cc and subject together but prefers direct participation")
    func directParticipation() {
        let messages = [mail(1, to: [anna]), mail(2, cc: [anna])]
        #expect(MailMatcher(terms: searchTerms("Anna cont")).matches(messages[1]))
        #expect(number(searchThreads(messages, terms: ["cont"], participant: anna.email).first?.message) == "1")
    }

    @Test("collapses a JMAP email in two mailboxes even without a Message-ID")
    func sameObjectInTwoMailboxes() {
        // In backends with labels the id is the same for all containers.
        let first = mail(1, thread: "t", hasMessageID: false)
        var copy = first
        copy.mailboxIDs = [RemoteMailboxID("Archive")]
        let other = mail(2, thread: "t")
        #expect(searchThreads([first, copy, other], terms: [], order: .newest, containers: .labels).first?.matches.count == 2)
    }

    @Test("promotes a full participant name over a recent mention in the subject")
    func participantOverMention() {
        let participant = mail(1, from: anna)
        let mention = mail(2, subject: "Anna")
        #expect(searchThreads([mention, participant], terms: ["anna"]).first?.message == participant)
    }
}
