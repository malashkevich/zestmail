import Foundation
import Testing
@testable import ZestCore

@Suite struct SenderPolicyTests {
    private func key(_ text: String) -> SenderKey { SenderKey(rawValue: text)! }

    @Test func keys() {
        #expect(SenderKey(address: " Ann@Example.COM ")?.rawValue == "ann@example.com")
        #expect(SenderKey(address: "@example.com") == nil && SenderKey(address: "nobody") == nil && SenderKey(address: "ann@") == nil)
        #expect(SenderKey(domainOf: "ann@News.example.com") == key("@news.example.com"))
        #expect(SenderKey.covering("a@x.news.example.com").map(\.rawValue)
            == ["a@x.news.example.com", "@x.news.example.com", "@news.example.com", "@example.com"])
        #expect(SenderKey.covering("root@localhost").map(\.rawValue) == ["root@localhost", "@localhost"])
        #expect(key("@example.com").covers("a@mail.example.com") && !key("@example.com").covers("a@badexample.com"))
        #expect(key("@gmail.com").isPublicDomain && !key("@example.com").isPublicDomain)
    }

    @Test func theMostParticularDecisionWins() {
        let decisions = SenderDecisions<SenderDecision>([key("@example.com"): .blocked, key("ann@example.com"): .allowed, key("@good.example.com"): .allowed])
        #expect(decisions("ann@example.com")?.value == .allowed)
        #expect(decisions("bob@example.com")?.key == key("@example.com"))
        #expect(decisions("x@very.good.example.com")?.value == .allowed)
        #expect(decisions("x@example.org") == nil)
    }

    @Test func whoWaitsInTheScreener() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let rules = ScreeningRules(since: start, own: ["me@example.com", "alias@example.com"], known: ["known@example.com"],
                                   writtenTo: ["written@example.com"], contacts: ["contact@example.com"], vips: ["vip@example.com"],
                                   decisions: .init([key("ok@example.com"): .allowed, key("@allowed.example"): .allowed,
                                                     key("no@example.com"): .blocked, key("@blocked.example"): .blocked]))
        for passes in ["me@example.com", "ALIAS@example.com ", "known@example.com", "written@example.com", "contact@example.com", "VIP@example.com",
                       "ok@example.com", "any@allowed.example", "any@mail.allowed.example", "no@example.com", "any@blocked.example", "", "nobody"] {
            #expect(!rules.holds(passes, date: start), "\(passes)")
        }
        // A list is a sender like any other.
        for waits in ["new@example.com", "newsletter@lists.example", "vip@example.org"] {
            #expect(rules.holds(waits, date: start), "\(waits)")
            #expect(!rules.holds(waits, date: start.addingTimeInterval(-1)))
        }
    }

    @Test func onlyAMessageToTheOwnerAloneWakes() {
        func address(_ email: String) -> EmailAddress { EmailAddress(email: email) }
        let me = address("Me@example.com"), alias = address("alias@example.com"), ann = address("ann@example.com"), bob = address("bob@example.com")
        func wakes(_ from: EmailAddress, to: [EmailAddress], cc: [EmailAddress] = []) -> Bool {
            MuteRule.wakes(from: [from], to: to, cc: cc, own: ["me@example.com", "alias@example.com"])
        }
        #expect(wakes(ann, to: [me]) && wakes(ann, to: [alias]) && wakes(ann, to: [me, alias]))
        #expect(!wakes(ann, to: [me, bob]) && !wakes(ann, to: [me], cc: [bob]) && !wakes(ann, to: [bob]) && !wakes(ann, to: []))
        #expect(!wakes(ann, to: [bob], cc: [me]) && !wakes(me, to: [me]))
    }
}
