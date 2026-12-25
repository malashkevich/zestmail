import Foundation
import Testing
import ZestCore
@testable import ZestSmartInbox

private let owner = "me@example.org"
private let alice = "alice@example.org"
private let robot = "notifications@tracker.example"

private struct Mail: InboxClassifiable, Equatable {
    var id: RemoteMessageID
    var from: [EmailAddress]
    var to = [EmailAddress(email: owner)]
    var isRead = false
    var isFlagged = false
    var isBulk = false
    var hasInvitation = false

    init(_ id: String, _ from: String = alice, isRead: Bool = false, isFlagged: Bool = false, isBulk: Bool = false, hasInvitation: Bool = false) {
        self.id = RemoteMessageID(id)
        self.from = from.isEmpty ? [] : [EmailAddress(email: from)]
        self.isRead = isRead; self.isFlagged = isFlagged; self.isBulk = isBulk; self.hasInvitation = hasInvitation
    }
}

private func rules(_ people: [InboxCorrespondent] = [], _ preferences: InboxPreferences = .init(), ranker: InboxRanker? = nil) -> InboxClassifier {
    InboxClassifier(owner: owner, correspondents: people, preferences: preferences, ranker: ranker)
}

@Suite("Inbox categories") struct InboxCategoryTests {
    @Test func aConversationIsExactlyOneOfThree() {
        #expect(rules().classify(Mail("1")).category == .people)
        #expect(rules().classify(Mail("2", robot)).category == .notifications)
        #expect(rules().classify(Mail("3", isBulk: true)).category == .newsletters)
        #expect(rules().classify(Mail("4", hasInvitation: true)).category == .notifications)
        // Bulk mail is a newsletter whoever it is from, as in the search.
        #expect(rules().classify(Mail("5", "noreply@shop.example", isBulk: true, hasInvitation: true)).category == .newsletters)
        #expect(rules().classify(Mail("6", "")).category == .people)
    }

    @Test func theSearchAndTheListAgreeOnNewsletters() {
        for headers in [["List-Id": "<a.example>"], ["List-Unsubscribe": "<https://a.example/u>"], ["Precedence": "bulk"],
                        ["Precedence": "bulk", "Auto-Submitted": "auto-replied"], [:]] {
            let list = ListHeaders { name in headers[name].map { [$0] } ?? [] }
            let header = RemoteHeader(id: .init("1"), from: [.init(email: alice)], date: .now, list: list)
            #expect((rules().classify(header).category == .newsletters) == list.isBulk, "\(headers)")
        }
    }

    @Test func somebodyTheUserKnowsIsAlwaysPeople() {
        let mail = [Mail("1", isBulk: true), Mail("2", hasInvitation: true), Mail("3", "Billing@Example.org")]
        let written = rules([], InboxPreferences(sentTo: [alice, "billing@example.org"]))
        let saved = rules([alice, "billing@example.org"].map { InboxCorrespondent(email: $0, isSaved: true) })
        for message in mail {
            #expect(rules().classify(message).category != .people)
            #expect(written.classify(message).category == .people)
            #expect(saved.classify(message).category == .people)
        }
        #expect(rules([InboxCorrespondent(email: alice)]).classify(mail[0]).category == .newsletters, "only received mail from them")
    }

    @Test func aConversationIsWhatItsNewestIncomingMessageIs() {
        #expect(rules().classify(conversation: [Mail("2", robot), Mail("1")]).category == .notifications)
        #expect(rules().classify(conversation: [Mail("2"), Mail("1", robot)]).category == .people)
        #expect(rules().classify(conversation: [Mail("3", owner), Mail("2", robot), Mail("1")]).category == .notifications)
        #expect(rules().classify(conversation: [Mail("1", owner)]).category == .people)
        let known = rules([], InboxPreferences(sentTo: [alice]))
        #expect(known.classify(conversation: [Mail("2", "bob@example.org", isBulk: true), Mail("1", isBulk: true)]).category == .people,
                "somebody the user knows takes part")
    }

    @Test func whatTheUserDecidedIsAboveTheRest() {
        let ranker: InboxRanker = { $0.contains(RemoteMessageID("ranked")) ? .notifications : nil }
        var preferences = InboxPreferences(senderCategories: [alice: .newsletters])
        func result(_ mail: Mail...) -> InboxClassification { rules([], preferences, ranker: ranker).classify(conversation: mail) }
        #expect((result(Mail("1")).category, result(Mail("1")).basis) == (.newsletters, .sender))
        #expect((result(Mail("ranked")).category, result(Mail("ranked")).basis) == (.newsletters, .sender))
        #expect((result(Mail("ranked", "bob@example.org")).category, result(Mail("ranked", "bob@example.org")).basis) == (.notifications, .ranker))
        #expect((result(Mail("2", robot)).category, result(Mail("2", robot)).basis) == (.notifications, .rules))
        preferences.mark(RemoteMessageID("1"), .category(.people))
        #expect((result(Mail("1")).category, result(Mail("1")).basis) == (.people, .conversation))
        // It stays when the conversation goes on, until a newer decision.
        #expect(result(Mail("2", robot), Mail("1")).category == .people)
        preferences.mark(RemoteMessageID("2"), .category(.newsletters))
        #expect(result(Mail("2", robot), Mail("1")).category == .newsletters)
    }

    @Test func aRankerIsAboveTheRules() {
        let known = rules([], InboxPreferences(sentTo: [alice]), ranker: { _ in .newsletters })
        #expect(known.classify(Mail("1")).category == .newsletters)
        #expect(known.classify(Mail("1")).reason == .writtenTo, "importance is not its business")
    }

    @Test(arguments: [
        robot, "notify@x.org", "alerts@x.org", "updates@x.org", "billing@x.org", "receipts@x.org", "support@x.org", "no-reply@x.org",
        "info-noreply@x.org", "account.no-reply@x.org", "please_do_not_reply@x.org", "calendar-notification@x.org", "order-updates@x.org",
        "account-security@x.org", "alerts2@x.org", "billing+42@x.org", "reply+a1b2c3@x.org", "help-desk@x.org", "customer.service@x.org",
        "ann@notifications.x.org", "123@noreply.x.org", "mailer-daemon@x.org", "ship.alert@x.org",
    ])
    func machines(_ address: String) { #expect(MachineSender.matches(address)) }

    @Test(arguments: [
        alice, "info@x.org", "hello@x.org", "office@x.org", "sales@x.org", "team@x.org", "contact@x.org", "nora@x.org", "bill@x.org",
        "ann.order@x.org", "service.master@x.org", "abbot@x.org", "alertson@x.org", "ann@notifications.org", "ann+billing@x.org",
        "42@x.org", "", "x", "@x.org", "+1@x.org", "bob.reply@x.org",
    ])
    func people(_ address: String) { #expect(!MachineSender.matches(address)) }
}

@Suite("Inbox sections") struct InboxGroupTests {
    @Test func whatWasLookedAtIsSeen() {
        for category in InboxCategory.allCases {
            let result = InboxClassification(category: category)
            #expect(result.group(isNew: true) == InboxGroup(category) && InboxGroup(category).category == category)
            #expect(result.group(isNew: false) == .seen)
            #expect(result.group(isNew: true, hasReturned: true) == .important)
            #expect(result.group(isNew: false, hasReturned: true) == .seen)
        }
    }

    @Test func onlyExplicitReasonsStandAbove() {
        for reason in InboxReason.allCases {
            let result = InboxClassification(reason: reason, category: .notifications)
            #expect(result.group(isNew: true) == (reason.isExplicit ? .important : .notifications))
            #expect(result.group(isNew: false) == (reason == .markedImportant ? .important : .seen))
        }
        #expect(InboxReason.allCases.filter { !$0.isExplicit } == [.writtenTo, .savedContact])
    }

    @Test func anExplicitReasonOfAnOlderMessageIsNotHiddenByTheCorrespondence() {
        let known = rules([], InboxPreferences(sentTo: [alice]))
        #expect(known.classify(conversation: [Mail("2"), Mail("1", isFlagged: true)]).reason == .flagged)
        #expect(known.classify(conversation: [Mail("2"), Mail("1", isRead: true, isFlagged: true)]).reason == .writtenTo)
        #expect(known.classify(conversation: [Mail("2", robot), Mail("1")]).reason == .writtenTo)
        #expect(known.classify(conversation: [Mail("2", robot), Mail("1", isRead: true)]).reason == nil)
    }

    @Test func aManualDecisionCountsForTheConversation() {
        var preferences = InboxPreferences(vip: [alice])
        preferences.mark(RemoteMessageID("1"), .important(false))
        #expect(rules([], preferences).classify(conversation: [Mail("2"), Mail("1")]).group(isNew: true) == .people)
        preferences.mark(RemoteMessageID("2"), .important(true))
        #expect(rules([], preferences).classify(conversation: [Mail("2"), Mail("1")]).group(isNew: false) == .important)
    }

    @Test func theOrderInsideASectionStays() {
        let mail = [Mail("6", robot), Mail("5", isFlagged: true), Mail("4"), Mail("3", isRead: true), Mail("2", isBulk: true), Mail("1", robot)]
        let classifier = rules()
        let sections = groupInbox(mail) { classifier.classify($0).group(isNew: !$0.isRead) }
        #expect(sections.map(\.group) == [.important, .people, .notifications, .newsletters, .seen])
        #expect(sections.map { $0.rows.map(\.id.rawValue) } == [["5"], ["4"], ["6", "1"], ["2"], ["3"]])
        #expect(groupInbox([Mail]()) { _ in .new }.isEmpty)
        #expect(groupInbox(mail) { $0.isRead ? .seen : .new }.map(\.group) == [.new, .seen])
    }
}
