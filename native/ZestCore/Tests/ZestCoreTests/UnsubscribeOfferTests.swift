import Foundation
import Testing
import ZestCore

/// Which way out of a mailing list is taken.
@Suite struct UnsubscribeOfferTests {
    private let web = URL(string: "https://list.example/u")!, mail = URL(string: "mailto:leave@list.example")!

    @Test func order() {
        #expect(UnsubscribeOffer(web: web, mail: mail, oneClick: .verified).method == .oneClick(web, needsConfirmation: false))
        #expect(UnsubscribeOffer(web: web, mail: mail, oneClick: .unavailable).method == .mail(mail))
        #expect(UnsubscribeOffer(web: web, oneClick: .unavailable).method == .page(web))
        #expect(UnsubscribeOffer(web: web, oneClick: .unverified).method == .oneClick(web, needsConfirmation: true))
        #expect(UnsubscribeOffer().method == nil)
    }
}
