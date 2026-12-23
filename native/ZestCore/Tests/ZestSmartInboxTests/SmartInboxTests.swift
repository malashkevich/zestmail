import Foundation
import Testing
import ZestCore
@testable import ZestSmartInbox


private let owner = "me@example.org"
private let alice = "alice@example.org"

private func address(_ email: String) -> EmailAddress { EmailAddress(email: email) }

/// `id` includes the folder and UIDVALIDITY, as the adapter builds it.
private func mail(_ id: String, folder: String = "INBOX", version: String = "17", from: String = alice,
                  to: [String] = [owner], cc: [String] = [], isFlagged: Bool = false, isRead: Bool = false,
                  subject: String = "") -> RemoteHeader {
    RemoteHeader(id: RemoteMessageID("\(folder):\(version):\(id)"), from: [address(from)], to: to.map(address),
                 cc: cc.map(address), subject: subject, date: Date(timeIntervalSince1970: 1_767_225_600),
                 isRead: isRead, isFlagged: isFlagged)
}

private func classifier(_ people: [InboxCorrespondent] = [], _ preferences: InboxPreferences = .init()) -> InboxClassifier {
    InboxClassifier(owner: owner, correspondents: people, preferences: preferences)
}

@Suite("Smart Inbox") struct SmartInboxTests {
    // In the original, buildMailPeople collects the people. Here this is ready input; MailPeopleTests checks
    // the count of outgoing messages.
    @Test("uses direct correspondence, even before Sent loads, but not repeated incoming mail or Cc")
    func correspondence() {
        let inboundOnly = classifier([InboxCorrespondent(email: alice)])
        #expect(inboundOnly.classify(mail("3")).reason == nil)
        let known = classifier([InboxCorrespondent(email: alice, hasWrittenTo: true)])
        #expect(known.classify(mail("5", from: "ALICE@example.org")).reason == .writtenTo)
        #expect(known.classify(mail("6", to: [], cc: [owner])).reason == nil)
        #expect(classifier([], InboxPreferences(sentTo: [alice])).classify(mail("7")).reason == .writtenTo)
        #expect(InboxReason.writtenTo.label == "You’ve written to them")
    }

    @Test("knows every address the user writes from")
    func aliases() {
        let rules = InboxClassifier(owner: owner, aliases: ["Alias@example.org"], correspondents: [],
                                    preferences: InboxPreferences(sentTo: [alice, "alias@example.org"]))
        #expect(rules.classify(mail("1", to: ["alias@example.org"])).reason == .writtenTo)
        #expect(rules.classify(mail("2", to: ["list@example.org"])).reason == nil)
        #expect(rules.classify(mail("3", from: "alias@example.org")).reason == nil)
    }

    @Test("promotes individual contacts and explicit flags, suppressing automatic mail")
    func contacts() {
        let bot = "no-reply@example.org"
        let rules = classifier([alice, bot].map { InboxCorrespondent(email: $0, isSaved: true) })
        #expect(rules.classify(mail("1")).reason == .savedContact)
        #expect(rules.classify(mail("2", to: [owner, "list@example.org"])).reason == nil)
        #expect(rules.classify(mail("3", from: bot)).reason == nil)
        #expect(rules.classify(mail("4", from: bot, isFlagged: true)).reason == .flagged)
    }

    @Test("keeps Interesting independent, honors explicit demotion even for a VIP, and can reset it")
    func marks() {
        let message = mail("1", isFlagged: true)
        var preferences = InboxPreferences(vip: [alice])
        preferences.mark(message.id, .important(false), .interesting(true))
        let rules = classifier([], preferences)
        #expect(rules.classify(message) == InboxClassification(reason: nil, isVIP: true, isManual: true, isInteresting: true))
        #expect(rules.classify(mail("2")).reason == .vipSender)
        preferences.mark(message.id, .important(nil))
        #expect(classifier([], preferences).classify(message)
            == InboxClassification(reason: .vipSender, isVIP: true, isManual: false, isInteresting: true))
        preferences.mark(message.id, .interesting(false))
        #expect(preferences.marks.isEmpty)
    }

    @Test("does not reapply a decision to a reused UID or another folder")
    func reusedUID() {
        var preferences = InboxPreferences()
        preferences.mark(mail("1").id, .important(true))
        let rules = classifier([], preferences)
        #expect(rules.classify(mail("1", isRead: true)).reason == .markedImportant)
        #expect(rules.classify(mail("1", version: "18")).reason == nil)
        #expect(rules.classify(mail("1", folder: "Other")).reason == nil)
    }

    @Test("preserves order in each section and excludes collapsed rows from navigation")
    func grouping() {
        let messages = [mail("4"), mail("3", isFlagged: true), mail("2"), mail("1", isFlagged: true)]
        func ids(_ rows: [RemoteHeader]) -> [String] { rows.map { String($0.id.rawValue.last!) } }
        let all = groupInbox(messages, classifier: classifier())
        #expect(ids(all.rows) == ["3", "1", "4", "2"])
        #expect(all.items.count == 6)
        let folded = groupInbox(messages, classifier: classifier(), collapsed: [.important])
        #expect(ids(folded.rows) == ["4", "2"])
        #expect(folded.items.first == .heading(InboxHeading(group: .important, count: 2, isCollapsed: true)))
        #expect(groupInbox(messages, classifier: classifier(), collapsed: [.important, .other]).items.count == 2)
        #expect(groupInbox([RemoteHeader](), classifier: classifier()) == GroupedInbox(items: [], rows: []))
    }

    // Storing per account is ZestStore's business; here is what gets stored.
    @Test("isolates preferences per mailbox without storing message content")
    func codable() throws {
        var preferences = InboxPreferences(mode: .newest, vip: [alice], sentTo: ["bob@example.org"])
        preferences.mark(mail("1", subject: "Secret subject").id, .important(true))
        let data = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(InboxPreferences.self, from: data) == preferences)
        #expect(!String(decoding: data, as: UTF8.self).contains("Secret subject"))
    }
}

// useInboxPreferences.ts and limits the original does not have.
@Suite("Inbox preferences") struct InboxPreferencesTests {
    @Test func togglesVIPByNormalizedAddress() {
        var preferences = InboxPreferences()
        preferences.toggleVIP(" Alice@Example.org ")
        #expect(preferences.vip == [alice])
        #expect(preferences.isVIP("ALICE@example.org"))
        preferences.toggleVIP(alice)
        preferences.toggleVIP("  ")
        #expect(preferences.vip.isEmpty)
    }

    @Test func remembersTheLatestRecipients() {
        var preferences = InboxPreferences()
        preferences.rememberRecipients((0..<501).map { address("p\($0)@x.org") })
        #expect(preferences.sentTo.count == 500)
        #expect(preferences.sentTo.first == "p1@x.org")
        preferences.rememberRecipients([address("P1@x.org")])
        #expect(preferences.sentTo.last == "p1@x.org")
        #expect(preferences.sentTo.count == 500)
    }

    @Test func keepsTheLatestMarks() {
        let ids = (0..<2001).map { RemoteMessageID("\($0)") }
        var preferences = InboxPreferences(marks: ids.dropLast().map { InboxMark(messageID: $0, isImportant: true) })
        // A repeated mark makes the message the most recent, so the next one is evicted.
        preferences.mark(ids[0], .interesting(true))
        preferences.mark(ids[2000], .important(false))
        #expect(preferences.marks.count == 2000)
        #expect(preferences.mark(for: ids[0]) == InboxMark(messageID: ids[0], isImportant: true, isInteresting: true))
        #expect(preferences.mark(for: ids[1]) == nil)
        preferences.forgetMarks()
        #expect(preferences.marks.isEmpty)
    }

    @Test(arguments: [
        ("noreply@x.org", true), ("no-reply@x.org", true), ("no.reply+42@x.org", true), ("no_reply-eu@x.org", true),
        ("do-not-reply@x.org", true), ("donotreply@x.org", true), ("donot.reply@x.org", true),
        ("mailer-daemon@x.org", true), ("noreply", true),
        // As in the original: a digit right after the word does not count as an automated address.
        ("noreply1@x.org", false), ("no--reply@x.org", false), ("nora@x.org", false), ("reply@x.org", false),
        ("info-noreply@x.org", false),
    ])
    func automatedSenders(_ sender: String, _ expected: Bool) {
        #expect(isAutomated(sender) == expected)
    }

    @Test func ownMailIsNotPromoted() {
        let rules = classifier([InboxCorrespondent(email: owner, isSaved: true, hasWrittenTo: true)])
        #expect(rules.classify(mail("1", from: owner)).reason == nil)
        #expect(rules.classify(RemoteHeader(id: RemoteMessageID("x"), date: .now)).reason == nil)
    }
}
