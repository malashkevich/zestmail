import ZestCore
import Foundation

// HubSpot's records as the interface sees them and messages as HubSpot sees them. A port of the plain functions of
// server/utils/hubspot-crm.ts and hubspot-log.ts.

struct HubspotRecord: Codable, Sendable, Equatable {
    var id: String
    var properties: [String: String?]

    /// A trimmed value; nil if it is empty.
    func text(_ name: String) -> String? { CrmMapping.text(properties[name] ?? nil) }
}

struct Pipeline: Codable, Sendable {
    struct Stage: Codable, Sendable { var id: String; var label: String }
    var id: String
    var stages: [Stage]
}

/// A message to log or to find in HubSpot.
public struct LoggableMessage: Hashable, Sendable {
    /// With or without angle brackets.
    public var messageID: String
    public var subject: String
    public var html: String?
    public var text: String?
    /// When it was sent, from its own Date header.
    public var date: Date
    /// Sent by the user, or received.
    public var sent: Bool
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]

    public init(messageID: String, subject: String, html: String? = nil, text: String? = nil, date: Date, sent: Bool,
                from: EmailAddress, to: [EmailAddress], cc: [EmailAddress] = []) {
        self.messageID = messageID; self.subject = subject; self.html = html; self.text = text; self.date = date
        self.sent = sent; self.from = from; self.to = to; self.cc = cc
    }

    /// The key a logged message is remembered by.
    var key: String { Self.key(messageID) }

    static func key(_ messageID: String) -> String {
        var id = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.hasPrefix("<") { id.removeFirst() }
        if id.hasSuffix(">") { id.removeLast() }
        return id.lowercased()
    }
}

enum CrmMapping {
    /// HubSpot keeps long bodies, but not without end. In UTF-16 units.
    static let maxBody = 256 * 1024

    static func text(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    static func recordURL(portal: Int, type: CrmRecordType, id: String) -> URL {
        URL(string: "https://app.hubspot.com/contacts/\(portal)/record/\(type.urlID)")!.appending(path: id)
    }

    // MARK: Dates

    static func date(_ value: String?) -> Date? {
        guard let value = text(value) else { return nil }
        return (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(value, strategy: .iso8601))
            ?? (try? Date(value, strategy: Date.ISO8601FormatStyle().year().month().day()))
    }

    /// "2026-12-17T10:00:00.000Z".
    static func timestamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// Whole milliseconds: `Double` arithmetic alone may land on a neighbour.
    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    // MARK: Records

    private static let lifecycle = [
        "subscriber": "Subscriber", "lead": "Lead", "marketingqualifiedlead": "Marketing qualified lead",
        "salesqualifiedlead": "Sales qualified lead", "opportunity": "Opportunity", "customer": "Customer",
        "evangelist": "Evangelist", "other": "Other",
    ]

    /// HubSpot's internal values as words: IN_PROGRESS → "In progress".
    static func humanize(_ value: String?) -> String? {
        guard let raw = text(value) else { return nil }
        // A custom stage is stored as a number; its label would need the schema scope.
        if raw.allSatisfy({ $0.isASCII && $0.isNumber }) { return nil }
        let words = raw.replacing(/[_-]+/, with: " ").lowercased()
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    static func contact(_ record: HubspotRecord, portal: Int, owner: String? = nil) -> CrmContact {
        let email = record.text("email") ?? ""
        let name = [record.text("firstname"), record.text("lastname")].compactMap { $0 }.joined(separator: " ")
        let stage = record.text("lifecyclestage")
        return CrmContact(
            id: record.id, name: name.isEmpty ? email : name, email: email, jobTitle: record.text("jobtitle"),
            company: record.text("company"), phone: record.text("phone") ?? record.text("mobilephone"),
            lifecycleStage: stage.flatMap { lifecycle[$0] ?? humanize($0) }, leadStatus: humanize(record.text("hs_lead_status")),
            owner: owner, lastContacted: date(record.text("notes_last_contacted")),
            url: recordURL(portal: portal, type: .contacts, id: record.id))
    }

    static func company(_ record: HubspotRecord, portal: Int) -> CrmCompany {
        let domain = record.text("domain")
        return CrmCompany(id: record.id, name: record.text("name") ?? domain ?? "Company", domain: domain,
                          logoURL: record.text("hs_logo_url").flatMap(logoURL),
                          url: recordURL(portal: portal, type: .companies, id: record.id))
    }

    /// Anyone in the account can type an address into the logo field, and loading it would tell that server who reads
    /// mail and when. So only HubSpot's own servers are asked.
    static func logoURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme == "https", let host = url.host()?.lowercased() else { return nil }
        let isHubspot = host.hasSuffix(".hubspot-logos.com")
            || host.wholeMatch(of: /([a-z0-9-]+\.)+hubspotusercontent(-[a-z0-9]+)?\.net/) != nil
        return isHubspot ? url : nil
    }

    /// Stage labels by "pipeline:stage", and by ":stage" for a deal whose pipeline didn't come back.
    static func stageLabels(_ pipelines: [Pipeline]) -> [String: String] {
        var labels: [String: String] = [:]
        for pipeline in pipelines {
            for stage in pipeline.stages {
                labels["\(pipeline.id):\(stage.id)"] = stage.label
                if labels[":\(stage.id)"] == nil { labels[":\(stage.id)"] = stage.label }
            }
        }
        return labels
    }

    static func deal(_ record: HubspotRecord, portal: Int, stages: [String: String]) -> CrmDeal {
        let stage = record.text("dealstage")
        let amount = record.text("amount").flatMap(Double.init)
        return CrmDeal(
            id: record.id, name: record.text("dealname") ?? "Deal",
            stage: stage.flatMap { stages["\(record.text("pipeline") ?? ""):\($0)"] ?? stages[":\($0)"] ?? humanize($0) },
            closed: record.text("hs_is_closed") == "true", won: record.text("hs_is_closed_won") == "true",
            amount: amount.flatMap { $0.isFinite ? $0 : nil }, currency: record.text("deal_currency_code"),
            closeDate: date(record.text("closedate")), url: recordURL(portal: portal, type: .deals, id: record.id))
    }

    /// Open deals first, then by close date, latest first.
    static func sorted(_ deals: [CrmDeal]) -> [CrmDeal] {
        func time(_ deal: CrmDeal) -> TimeInterval { deal.closeDate?.timeIntervalSince1970 ?? 0 }
        // `sorted` in Swift doesn't promise to keep the order of equals.
        return deals.enumerated().sorted { a, b in
            if a.element.closed != b.element.closed { return !a.element.closed }
            if time(a.element) != time(b.element) { return time(a.element) > time(b.element) }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// "Ada Lovelace" → first and last name, for a new contact.
    static func splitName(_ name: String?, email: String) -> (first: String?, last: String?) {
        guard let clean = text(name?.replacing(/["']/, with: "")), clean.lowercased() != email.lowercased() else { return (nil, nil) }
        let parts = clean.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count > 1 else { return (parts.first, nil) }
        return (parts.dropLast().joined(separator: " "), parts.last)
    }

    /// How the picker shows a HubSpot record.
    static func record(_ type: CrmRecordType, _ record: HubspotRecord) -> CrmRecord {
        switch type {
        case .contacts:
            let name = [record.text("firstname"), record.text("lastname")].compactMap { $0 }.joined(separator: " ")
            return CrmRecord(type: type, recordID: record.id, label: name.isEmpty ? record.text("email") ?? "Contact" : name,
                             description: name.isEmpty ? nil : record.text("email"))
        case .companies:
            return CrmRecord(type: type, recordID: record.id, label: record.text("name") ?? record.text("domain") ?? "Company",
                             description: record.text("domain"))
        case .deals:
            return CrmRecord(type: type, recordID: record.id, label: record.text("dealname") ?? "Deal")
        }
    }

    // MARK: Associations

    static func unique<T>(_ items: [T], by key: (T) -> CrmRecord.Key) -> [T] {
        var seen: Set<CrmRecord.Key> = []
        return items.filter { seen.insert(key($0)).inserted }
    }

    /// What to add and what to take away to get from one set of associations to another.
    static func difference(from current: [CrmRecord.Key], to desired: [CrmRecord.Key]) -> (add: [CrmRecord.Key], remove: [CrmRecord.Key]) {
        let had = Set(current), want = Set(desired)
        return (desired.filter { !had.contains($0) }, current.filter { !want.contains($0) })
    }

    // MARK: The email record

    private struct Person: Encodable {
        var email: String
        var firstName: String?
        var lastName: String?

        init(_ address: EmailAddress) {
            email = address.email
            let parts = (address.name ?? "").replacing(/["']/, with: "").split(whereSeparator: \.isWhitespace).map(String.init)
            firstName = parts.first
            lastName = parts.count > 1 ? parts.dropFirst().joined(separator: " ") : nil
        }
    }

    private struct Headers: Encodable {
        var from: Person, sender: Person, to: [Person], cc: [Person]
        /// Always empty: BCC is never sent to HubSpot.
        var bcc: [Person] = []
    }

    static func emailProperties(_ message: LoggableMessage, ownerID: String?) throws -> [String: String] {
        let headers = Headers(from: Person(message.from), sender: Person(message.from), to: message.to.map(Person.init),
                              cc: message.cc.map(Person.init))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var properties = [
            "hs_timestamp": timestamp(message.date),
            "hs_email_direction": message.sent ? "EMAIL" : "INCOMING_EMAIL",
            "hs_email_status": "SENT",
            "hs_email_subject": clipped(message.subject, 1000),
            "hs_email_headers": String(decoding: try encoder.encode(headers), as: UTF8.self),
        ]
        if let html = message.html, !html.isEmpty { properties["hs_email_html"] = clipped(html, maxBody) }
        if let text = message.text, !text.isEmpty { properties["hs_email_text"] = clipped(text, maxBody) }
        if let ownerID { properties["hubspot_owner_id"] = ownerID }
        return properties
    }

    /// At most `limit` UTF-16 units, never half a character.
    static func clipped(_ value: String, _ limit: Int) -> String {
        guard let end = value.utf16.index(value.startIndex, offsetBy: limit, limitedBy: value.endIndex), end < value.endIndex else { return value }
        return String(value[..<value.rangeOfComposedCharacterSequence(at: end).lowerBound])
    }

    // MARK: Finding a message

    /// "Re: Fwd: NDA " and "nda" are the same conversation's subject.
    static func sameSubject(_ a: String?, _ b: String?) -> Bool {
        func plain(_ value: String?) -> String {
            (value ?? "").replacing(/^\s*((re|fwd?|aw|sv|wg|tr)\s*(\[\d+\])?\s*:\s*)+/.ignoresCase(), with: "")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        return plain(a) == plain(b)
    }

    /// Whether an email record's From is this address; a record without headers can't say otherwise.
    static func sentBy(_ headers: String?, _ address: String) -> Bool {
        struct Headers: Decodable { struct From: Decodable { var email: String? }; var from: From? }
        guard let headers, let email = (try? JSONDecoder().decode(Headers.self, from: Data(headers.utf8)))?.from?.email,
              !email.isEmpty else { return true }
        return email.lowercased() == address.lowercased()
    }
}
