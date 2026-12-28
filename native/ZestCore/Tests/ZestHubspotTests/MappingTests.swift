import Foundation
import Testing
import ZestCore
@testable import ZestHubspot

struct MappingTests {
    let portal = 1_111_111
    private func record(_ id: String, _ properties: [String: String?]) -> HubspotRecord { HubspotRecord(id: id, properties: properties) }

    @Test func contactFields() {
        let contact = CrmMapping.contact(record("501", [
            "firstname": "Ada", "lastname": "Lovelace", "email": "ada@example.com", "jobtitle": "CTO", "company": "Engines Ltd",
            "phone": "", "mobilephone": "+44 20 1234", "lifecyclestage": "salesqualifiedlead", "hs_lead_status": "IN_PROGRESS",
            "notes_last_contacted": "2026-12-01T10:00:00Z",
        ]), portal: portal, owner: "Grace Hopper")
        #expect(contact == CrmContact(
            id: "501", name: "Ada Lovelace", email: "ada@example.com", jobTitle: "CTO", company: "Engines Ltd", phone: "+44 20 1234",
            lifecycleStage: "Sales qualified lead", leadStatus: "In progress", owner: "Grace Hopper",
            lastContacted: Date(timeIntervalSince1970: 1_796_119_200), url: URL(string: "https://app.hubspot.com/contacts/1111111/record/0-1/501")!))
        #expect(CrmMapping.contact(record("1", ["email": "x@example.com", "firstname": nil]), portal: portal).name == "x@example.com")
    }

    @Test func wordsForInternalValues() {
        #expect(CrmMapping.humanize("1234567") == nil)
        #expect(CrmMapping.humanize("  ") == nil)
        #expect(CrmMapping.humanize("ATTEMPTED_TO_CONTACT") == "Attempted to contact")
    }

    @Test func companyWithoutName() {
        #expect(CrmMapping.company(record("9", ["name": nil, "domain": "engines.example"]), portal: portal)
            == CrmCompany(id: "9", name: "engines.example", domain: "engines.example", url: URL(string: "https://app.hubspot.com/contacts/1111111/record/0-2/9")!))
    }

    @Test func logosOnlyFromHubspot() {
        func logo(_ url: String) -> URL? { CrmMapping.company(record("9", ["name": "Engines", "hs_logo_url": url]), portal: portal).logoURL }
        #expect(logo("https://na1.hubspot-logos.com/949d6868") != nil)
        #expect(logo("https://1111111.fs1.hubspotusercontent-na1.net/hubfs/logo.png") != nil)
        #expect(logo("http://na1.hubspot-logos.com/949d6868") == nil)
        #expect(logo("https://tracker.example/logo.png") == nil)
        #expect(logo("https://hubspot-logos.com.tracker.example/logo.png") == nil)
        #expect(logo("https://evilhubspot-logos.com/logo.png") == nil)
    }

    @Test func dealStages() {
        let stages = CrmMapping.stageLabels([.init(id: "default", stages: [.init(id: "contractsent", label: "Contract sent")]),
                                             .init(id: "other", stages: [.init(id: "contractsent", label: "Paperwork out")])])
        func deal(_ pipeline: String) -> CrmDeal {
            CrmMapping.deal(record("7", ["dealname": "Engines", "dealstage": "contractsent", "pipeline": pipeline, "amount": "1200.5",
                                         "deal_currency_code": "EUR", "hs_is_closed": "false"]), portal: portal, stages: stages)
        }
        #expect(deal("other").stage == "Paperwork out" && deal("other").amount == 1200.5 && !deal("other").closed && deal("other").currency == "EUR")
        #expect(deal("gone").stage == "Contract sent")
        #expect(CrmMapping.deal(record("1", ["amount": "lots"]), portal: portal, stages: [:]).amount == nil)
        #expect(CrmMapping.deal(record("1", ["amount": "nan"]), portal: portal, stages: [:]).amount == nil)
    }

    @Test func openDealsFirst() {
        func deal(_ id: String, _ closed: Bool, _ date: String?) -> CrmDeal {
            CrmDeal(id: id, name: id, closed: closed, won: false, closeDate: CrmMapping.date(date), url: URL(string: "https://x")!)
        }
        #expect(CrmMapping.sorted([deal("old-open", false, "2026-01-01"), deal("won", true, "2026-12-01"), deal("new-open", false, "2026-11-01"),
                                   deal("undated", false, nil)]).map(\.id) == ["new-open", "old-open", "undated", "won"])
    }

    @Test func splittingNames() {
        #expect(CrmMapping.splitName("Ada King Lovelace", email: "ada@example.com") == ("Ada King", "Lovelace"))
        #expect(CrmMapping.splitName("\"Ada\"", email: "ada@example.com") == ("Ada", nil))
        #expect(CrmMapping.splitName("ada@example.com", email: "ada@example.com") == (nil, nil))
        #expect(CrmMapping.splitName(nil, email: "ada@example.com") == (nil, nil))
    }

    // MARK: Logging

    private let sent = LoggableMessage(
        messageID: "<a@b>", subject: "NDA", html: "<p>Hi Sarah</p>", date: Date(timeIntervalSince1970: 1_797_501_600), sent: true,
        from: .init(name: "Alex Morgan", email: "alex@alder.example"), to: [.init(name: "Sarah Spence", email: "sarah@redbridge.example")],
        cc: [.init(email: "ops@redbridge.example")])

    @Test func emailRecord() throws {
        let properties = try CrmMapping.emailProperties(sent, ownerID: "77")
        #expect(properties["hs_timestamp"] == "2026-12-17T10:00:00.000Z")
        #expect(properties["hs_email_direction"] == "EMAIL" && properties["hs_email_status"] == "SENT")
        #expect(properties["hs_email_subject"] == "NDA" && properties["hs_email_html"] == "<p>Hi Sarah</p>" && properties["hubspot_owner_id"] == "77")
        let headers = try JSONDecoder().decode(JSON.self, from: Data(properties["hs_email_headers"]!.utf8))
        let me = JSON.object(["email": .string("alex@alder.example"), "firstName": .string("Alex"), "lastName": .string("Morgan")])
        #expect(headers == .object([
            "from": me, "sender": me, "cc": .array([.object(["email": .string("ops@redbridge.example")])]), "bcc": .array([]),
            "to": .array([.object(["email": .string("sarah@redbridge.example"), "firstName": .string("Sarah"), "lastName": .string("Spence")])]),
        ]))
    }

    @Test func receivedMessage() throws {
        var message = sent
        message.sent = false; message.html = nil; message.text = "Hi"
        let properties = try CrmMapping.emailProperties(message, ownerID: nil)
        #expect(properties["hs_email_direction"] == "INCOMING_EMAIL" && properties["hs_email_text"] == "Hi")
        #expect(properties["hs_email_html"] == nil && properties["hubspot_owner_id"] == nil)
    }

    @Test func longBodiesAreCut() {
        #expect(CrmMapping.clipped("abc", 3) == "abc")
        #expect(CrmMapping.clipped("abcd", 3) == "abc")
        #expect(CrmMapping.clipped("ab👍c", 3) == "ab")
    }

    @Test func associations() {
        #expect(CrmRecordType.allCases.map(\.emailAssociationType) == [198, 186, 210])
        let (add, remove) = CrmMapping.difference(from: [.init(.contacts, "1"), .init(.deals, "3")], to: [.init(.contacts, "1"), .init(.companies, "2")])
        #expect(add == [.init(.companies, "2")] && remove == [.init(.deals, "3")])
        let keys: [CrmRecord.Key] = [.init(.contacts, "1"), .init(.deals, "1"), .init(.contacts, "1")]
        #expect(CrmMapping.unique(keys) { $0 } == [.init(.contacts, "1"), .init(.deals, "1")])
    }

    @Test func pickerNames() {
        #expect(CrmMapping.record(.contacts, record("1", ["firstname": "Sarah", "lastname": "Spence", "email": "sarah@redbridge.example"]))
            == CrmRecord(type: .contacts, recordID: "1", label: "Sarah Spence", description: "sarah@redbridge.example"))
        #expect(CrmMapping.record(.contacts, record("2", ["email": "x@y.com"])) == CrmRecord(type: .contacts, recordID: "2", label: "x@y.com"))
        #expect(CrmMapping.record(.companies, record("3", ["name": "Redbridge", "domain": "redbridge.example"])).description == "redbridge.example")
        #expect(CrmMapping.record(.deals, record("4", ["dealname": "Brand Tracker"])).label == "Brand Tracker")
    }

    @Test func matchingMessages() {
        #expect(CrmMapping.sameSubject("Re: Fwd: NDA  draft", "nda draft"))
        #expect(CrmMapping.sameSubject("RE[2]: NDA", "NDA"))
        #expect(!CrmMapping.sameSubject("NDA", "NDA v2"))
        #expect(CrmMapping.sentBy(#"{"from":{"email":"Sarah@Redbridge.example"}}"#, "sarah@redbridge.example"))
        #expect(!CrmMapping.sentBy(#"{"from":{"email":"other@x.com"}}"#, "sarah@redbridge.example"))
        #expect(CrmMapping.sentBy(nil, "sarah@redbridge.example") && CrmMapping.sentBy("not json", "sarah@redbridge.example"))
        #expect(LoggableMessage.key(" <A@B> ") == "a@b")
    }

    @Test func colleaguesGoLast() {
        let own = OwnDomains(emails: ["me@alder.example", "me@gmail.com"])
        #expect(own.contains("eu.alder.example") && own.contains("www.Alder.example") && !own.contains("notalder.example") && !own.contains("gmail.com") && !own.contains(nil))
        #expect(own.othersFirst(["a@alder.example", "b@x.com", "c@alder.example", "d@y.com"], domain: OwnDomains.domain) == ["b@x.com", "d@y.com", "a@alder.example", "c@alder.example"])
    }

    @Test func domainsChosenByHand() {
        for text in ["alder.example", " @Alder.example ", "ann@alder.example", "https://www.alder.example/about?x=1", "alder.example:443"] {
            #expect(OwnDomains.normalized(text) == "alder.example", "\(text)")
        }
        for text in ["", "  ", "alder", "@", "two words.example", ".example", "https://"] { #expect(OwnDomains.normalized(text) == nil, "\(text)") }
        let chosen = OwnDomains(domains: ["northwind.example", "Alder.example", "gmail.com", "nonsense"])
        #expect(chosen.names == ["alder.example", "gmail.com", "northwind.example"])
        #expect(chosen.contains("mail.northwind.example") && chosen.contains("gmail.com") && !chosen.contains("contoso.example"))
        #expect(!OwnDomains(domains: []).contains("alder.example"))
    }
}
