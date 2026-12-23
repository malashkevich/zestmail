import Foundation

// What the panel beside a message shows.

public struct CrmContact: Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var email: String
    public var jobTitle: String?
    /// The company field on the contact itself.
    public var company: String?
    public var phone: String?
    /// For example, "Lead" or "Customer".
    public var lifecycleStage: String?
    /// For example, "In progress".
    public var leadStatus: String?
    /// The HubSpot user who owns the contact.
    public var owner: String?
    public var lastContacted: Date?
    public var url: URL
}

public struct CrmCompany: Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var domain: String?
    /// The logo HubSpot found for the company. Only an address on HubSpot's own servers.
    public var logoURL: URL?
    public var url: URL
}

public struct CrmDeal: Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// The stage's label, for example "Contract sent".
    public var stage: String?
    public var closed: Bool
    public var won: Bool
    public var amount: Double?
    public var currency: String?
    public var closeDate: Date?
    public var url: URL
}

/// Who someone is in HubSpot: no contact when they aren't in it yet.
public struct CrmPerson: Hashable, Sendable {
    public var email: String
    public var contact: CrmContact?
    public var companies: [CrmCompany]
    /// Open deals first, then the most recent.
    public var deals: [CrmDeal]
}

public enum CrmRecordType: String, Hashable, Sendable, Codable, CaseIterable {
    case contacts, companies, deals

    /// Object type ids in links into HubSpot.
    var urlID: String {
        switch self {
        case .contacts: "0-1"
        case .companies: "0-2"
        case .deals: "0-3"
        }
    }

    /// HubSpot's own association types from an email (HUBSPOT_DEFINED).
    var emailAssociationType: Int {
        switch self {
        case .contacts: 198
        case .companies: 186
        case .deals: 210
        }
    }

    /// The properties the panel and the picker read.
    var properties: [String] {
        switch self {
        case .contacts: ["firstname", "lastname", "email", "jobtitle", "company", "phone", "mobilephone", "lifecyclestage",
                         "hs_lead_status", "hubspot_owner_id", "notes_last_contacted"]
        case .companies: ["name", "domain", "hs_logo_url"]
        case .deals: ["dealname", "dealstage", "pipeline", "amount", "deal_currency_code", "closedate", "hs_is_closed",
                      "hs_is_closed_won"]
        }
    }
}

/// A HubSpot record a message can be associated with.
public struct CrmRecord: Hashable, Sendable, Identifiable {
    public struct Key: Hashable, Sendable {
        public var type: CrmRecordType
        public var id: String
        public init(_ type: CrmRecordType, _ id: String) { self.type = type; self.id = id }
    }

    public var type: CrmRecordType
    public var recordID: String
    public var label: String
    /// The contact's address, the company's domain, the deal's stage.
    public var description: String?
    /// A contact and a deal may share a number, so the identity includes the type.
    public var id: Key { Key(type, recordID) }

    public init(type: CrmRecordType, recordID: String, label: String, description: String? = nil) {
        self.type = type; self.recordID = recordID; self.label = label; self.description = description
    }
}

/// A message logged to HubSpot: the email record and what it's associated with.
public struct CrmLogged: Hashable, Sendable {
    public var emailID: String
    public var records: [CrmRecord]
    public var url: URL?
}

/// A message's status in HubSpot.
public struct CrmMessageStatus: Hashable, Sendable {
    public var logged: CrmLogged?
    /// What it would be logged to. Empty if it is logged.
    public var suggestions: [CrmRecord]
    public init(logged: CrmLogged? = nil, suggestions: [CrmRecord] = []) { self.logged = logged; self.suggestions = suggestions }
}

public struct HubspotStatus: Hashable, Sendable {
    public var isConnected: Bool
    /// HubSpot stopped accepting the connection, or it lacks access the app now asks for.
    public var needsReconnect: Bool
    public var portalID: Int?
    /// For example, "acme.hubspot.com".
    public var hubDomain: String?
    /// The HubSpot user who connected it.
    public var user: String?
    public var isReady: Bool { isConnected && !needsReconnect }

    public init(isConnected: Bool = false, needsReconnect: Bool = false, portalID: Int? = nil, hubDomain: String? = nil,
                user: String? = nil) {
        self.isConnected = isConnected; self.needsReconnect = needsReconnect; self.portalID = portalID
        self.hubDomain = hubDomain; self.user = user
    }
}
