import Foundation

// A neutral description of a mailbox for FakeBackend, without identifiers of any particular provider. The same
// set of messages is laid out in "labels" or "folders" mode inside FakeBackend.

/// Where the message "really" is. In "folders" mode this is its only folder, in "labels" mode the main label
/// (archive means no Inbox label).
public enum FakeLocation: Hashable, Sendable {
    /// Allowed: inbox, sent, drafts, archive, junk, trash. flagged and all are virtual, nothing is put there.
    case role(MailboxRole)
    /// A custom container, the path uses "/", for example "Work/Projects".
    case user(String)
}

public struct FakeAttachment: Hashable, Sendable {
    public var filename: String
    public var mimeType: String
    public var data: Data
    public init(filename: String, mimeType: String, data: Data) {
        self.filename = filename; self.mimeType = mimeType; self.data = data
    }
}

public struct FakeMessage: Hashable, Sendable {
    /// A stable number of the message in the data set. Message-ID is built from it.
    public var key: Int
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var subject: String
    public var text: String
    public var html: String?
    public var attachments: [FakeAttachment]
    public var date: Date
    public var isRead: Bool
    public var isFlagged: Bool
    public var location: FakeLocation
    /// Additional custom labels (paths). Used only in "labels" mode.
    public var extraLabels: [String]
    /// key of the message this one replies to.
    public var replyTo: Int?
    /// Lines on top of the header of the raw message, as "Name: value".
    public var headerLines: [String] = []

    public init(key: Int, from: EmailAddress, to: [EmailAddress], cc: [EmailAddress] = [],
                subject: String, text: String, html: String? = nil, attachments: [FakeAttachment] = [],
                date: Date, isRead: Bool = true, isFlagged: Bool = false,
                location: FakeLocation = .role(.inbox), extraLabels: [String] = [], replyTo: Int? = nil, headerLines: [String] = []) {
        self.key = key; self.from = from; self.to = to; self.cc = cc
        self.subject = subject; self.text = text; self.html = html; self.attachments = attachments
        self.date = date; self.isRead = isRead; self.isFlagged = isFlagged
        self.location = location; self.extraLabels = extraLabels; self.replyTo = replyTo
        self.headerLines = headerLines
    }

    public var rfcMessageID: String { "fake-\(key)@zestmail.example" }

    /// Preview for the list: the first characters of the text without line breaks.
    public var preview: String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return String(flat.prefix(160))
    }
}

public struct FakeDataset: Sendable {
    /// The mailbox owner.
    public var owner: EmailAddress
    /// Custom containers (paths). A parent must come before its child.
    public var userMailboxes: [String]
    public var messages: [FakeMessage]

    public init(owner: EmailAddress, userMailboxes: [String], messages: [FakeMessage]) {
        self.owner = owner; self.userMailboxes = userMailboxes; self.messages = messages
    }
}

// MARK: - Sample data set

extension FakeMessage {
    /// The header of a mailing list as it arrives: with the mark of the receiving server and a signature over the offer.
    /// - Parameter dkim: what the receiving server says about the signature; nil: it says nothing.
    public static func listHeader(id: String, links: [String], oneClick: Bool = false, dkim: String? = "pass") -> [String] {
        let domain = id.split(separator: ".").suffix(2).joined(separator: ".")
        return ["Received: from out.\(domain) by mx.zestmail.example with ESMTPS id 1"]
            + (dkim.map { ["Authentication-Results: mx.zestmail.example; dkim=\($0) header.d=\(domain)"] } ?? [])
            + ["DKIM-Signature: v=1; a=rsa-sha256; d=\(domain); s=s1; h=From:Subject:List-Unsubscribe:List-Unsubscribe-Post; bh=eA==; b=eA==",
               "List-Id: <\(id)>", "List-Unsubscribe: " + links.map { "<\($0)>" }.joined(separator: ",\r\n ")]
            + (oneClick ? ["List-Unsubscribe-Post: List-Unsubscribe=One-Click"] : [])
    }
}

extension FakeDataset {
    /// A deterministic set of about 120 messages. Dates count back from `now`.
    public static func sample(now: Date = Date()) -> FakeDataset {
        var builder = SampleBuilder(now: now)
        return builder.build()
    }
}

/// A simple deterministic generator (LCG), so that the set does not depend on the launch.
private struct SeededGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }
    mutating func int(_ range: Range<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }
    mutating func chance(_ percent: Int) -> Bool { int(0..<100) < percent }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0..<items.count)] }
}

private struct SampleBuilder {
    let now: Date
    var rng = SeededGenerator(seed: 0xC17_2005)
    var messages: [FakeMessage] = []
    var minutesAgo = 7

    let me = EmailAddress(name: "Alex Morgan", email: "alex@zestmail.example")

    let people: [EmailAddress] = [
        EmailAddress(name: "Priya Raman", email: "priya@northwind.example"),
        EmailAddress(name: "Zoë Brontë", email: "zoe@atelier.example"),
        EmailAddress(name: "Иван Петров", email: "ivan.petrov@example.ru"),
        EmailAddress(name: "山田太郎", email: "taro.yamada@example.jp"),
        EmailAddress(name: "José Álvarez", email: "jose@lumen.example"),
        EmailAddress(name: "Sam O'Neil", email: "sam@contoso.example"),
        EmailAddress(name: "Lena Fischer", email: "lena.fischer@example.de"),
        EmailAddress(name: nil, email: "notifications@tracker.example"),
        EmailAddress(name: "Chen Wei", email: "chen.wei@example.cn"),
        EmailAddress(name: "Maya Johnson", email: "maya@contoso.example"),
    ]

    let topics = [
        "Quarterly planning", "Design review", "Budget follow-up", "Launch checklist",
        "Customer feedback", "Hiring update", "Offsite logistics", "Contract renewal",
        "Roadmap draft", "Weekly sync notes", "Bug triage", "Invoice question",
        "Встреча в четверг", "Grüße aus München", "会議の議事録", "Café ☕ on Friday?",
        "Données du projet", "Retro: what went well", "Security review", "Partnership idea",
    ]

    let openers = [
        "Hi Alex,", "Hello,", "Hey Alex —", "Good morning,", "Привет!", "Hi team,",
    ]

    let bodies = [
        "Following up on our conversation from earlier this week. I've attached my notes below and would love your thoughts before Thursday.",
        "Quick update: the numbers look better than expected, but we still need to confirm the timeline with finance.",
        "Could you take a look at the latest draft? I changed the second section based on the feedback from the last review.",
        "Just a reminder that the deadline moved to next Monday. Let me know if that causes any trouble on your side.",
        "Thanks for the quick turnaround! Everything looks good to me, so let's ship it.",
        "Я посмотрел документ — в целом всё отлично, есть пара мелких замечаний по срокам.",
        "I'm out of office until Wednesday with limited access to email. For anything urgent, please reach out to Maya.",
        "Here is the summary of decisions we made today, plus the open questions we still need to answer.",
    ]

    init(now: Date) { self.now = now }

    /// The next date: messages go from newest to oldest with uneven steps.
    mutating func nextDate() -> Date {
        let date = now.addingTimeInterval(TimeInterval(-minutesAgo * 60))
        minutesAgo += rng.int(25..<400)
        return date
    }

    mutating func add(_ make: (Int, Date) -> FakeMessage) {
        let key = messages.count + 1
        messages.append(make(key, nextDate()))
    }

    mutating func build() -> FakeDataset {
        addSpecialMessages()
        // The rest is ordinary correspondence spread over the containers.
        let plan: [(FakeLocation, Int)] = [
            (.role(.inbox), 52), (.role(.archive), 22), (.role(.sent), 12), (.role(.drafts), 3),
            (.role(.junk), 4), (.role(.trash), 5), (.user("Work"), 5), (.user("Work/Projects"), 4),
            (.user("Personal"), 3), (.user("Receipts"), 4),
        ]
        var locations: [FakeLocation] = plan.flatMap { Array(repeating: $0.0, count: $0.1) }
        // Shuffle deterministically so that containers alternate in time.
        for index in stride(from: locations.count - 1, to: 0, by: -1) {
            locations.swapAt(index, rng.int(0..<(index + 1)))
        }
        for location in locations { addRegular(in: location) }
        addInvitation()
        addNotifications()

        return FakeDataset(owner: me,
                           userMailboxes: ["Work", "Work/Projects", "Personal", "Receipts"],
                           messages: messages)
    }

    /// About the event that `FakeCalendarBackend.demo` has. Outside the sequence of dates, so that the others stay.
    mutating func addInvitation() {
        let event = FakeCalendarBackend.demoInvitation(to: me, now: now, zone: .current)
        messages.append(FakeMessage(
            key: messages.count + 1, from: event.organizer ?? me, to: [me], subject: "Invitation: \(event.title)",
            text: "Hi Alex,\n\nLet’s agree on the new price list before it goes to the customers.\n\nMaya",
            attachments: [.invitation(to: event)], date: now.addingTimeInterval(-26 * 3600)))
    }

    /// From programs. Outside the sequence of dates too.
    mutating func addNotifications() {
        let tracker = EmailAddress(name: "Tracker", email: "notifications@tracker.example")
        let letters: [(from: EmailAddress, subject: String, text: String, hours: Double, isRead: Bool)] = [
            (tracker, "[Zest] Build 482 passed", "All 316 checks passed on the branch “calmer-inbox”.", 1.4, false),
            (EmailAddress(name: "Lumen Travel", email: "receipts@lumen.example"), "Your receipt for booking LT-20417",
             "Thank you for your booking.\n\nTwo nights, breakfast included: $178.00", 5.2, false),
            (EmailAddress(name: "Contoso ID", email: "account-security@contoso.example"), "New sign-in on a Mac",
             "Somebody signed in to your account on a new device. If it was you, there is nothing to do.", 20.5, false),
            (tracker, "[Zest] Build 479 failed", "2 of 316 checks failed on the branch “calmer-inbox”.", 31, true),
        ]
        for letter in letters {
            messages.append(FakeMessage(key: messages.count + 1, from: letter.from, to: [me], subject: letter.subject, text: letter.text,
                                        date: now.addingTimeInterval(-letter.hours * 3600), isRead: letter.isRead))
        }
    }

    mutating func addRegular(in location: FakeLocation) {
        let me = self.me
        let picked = rng.pick(people), outgoing = location == .role(.sent) || location == .role(.drafts)
        // Nobody writes to a robot.
        let person = outgoing && picked.name == nil ? people[0] : picked
        let topic = rng.pick(topics)
        let opener = rng.pick(openers)
        let body = rng.pick(bodies)
        let isReply = rng.chance(35)
        let unread = !outgoing && location != .role(.trash) && rng.chance(location == .role(.inbox) ? 35 : 10)
        let flagged = rng.chance(10)
        var extra: [String] = []
        if location == .role(.inbox) {
            if rng.chance(15) { extra.append("Work") }
            if rng.chance(8) { extra.append("Personal") }
        }
        let ccPerson = rng.chance(20) ? [rng.pick(people)] : []
        let signature = outgoing ? "Alex" : (person.name ?? person.email)
        add { key, date in
            FakeMessage(
                key: key,
                from: outgoing ? me : person,
                to: outgoing ? [person] : [me],
                cc: ccPerson,
                subject: (isReply ? "Re: " : "") + topic,
                text: "\(opener)\n\n\(body)\n\nBest,\n\(signature)",
                date: date, isRead: !unread, isFlagged: flagged,
                location: location, extraLabels: extra)
        }
    }

    mutating func addSpecialMessages() {
        let me = self.me, people = self.people
        let priya = people[0], zoe = people[1], ivan = people[2], taro = people[3], lena = people[6]

        // An HTML newsletter.
        add { key, date in
            FakeMessage(
                key: key, from: EmailAddress(name: "Zest Weekly", email: "news@weekly.example"),
                to: [me], subject: "This week: 5 tips for a calmer inbox",
                text: "This week: 5 tips for a calmer inbox.\n\n1. Archive aggressively.\n2. Flag only what needs action.\n3. Batch your replies.\n4. Unsubscribe from noise.\n5. Close the app.",
                html: """
                <html><body style="font-family: -apple-system, sans-serif">
                <h1 style="color:#e8890c">5 tips for a calmer inbox</h1>
                <p>Small habits that keep <b>email</b> from running your day.</p>
                <ol><li>Archive aggressively.</li><li>Flag only what needs action.</li>
                <li>Batch your replies.</li><li>Unsubscribe from noise.</li><li>Close the app.</li></ol>
                <p><a href="https://weekly.example/read">Read online</a></p>
                </body></html>
                """,
                date: date, isRead: false, location: .role(.inbox),
                headerLines: FakeMessage.listHeader(id: "letter.weekly.example", links: ["mailto:leave@weekly.example?subject=leave", "https://weekly.example/unsubscribe?id=1"],
                                                    oneClick: true))
        }

        // Attachments, including one with a non-ASCII name.
        add { key, date in
            FakeMessage(
                key: key, from: priya, to: [me], cc: [people[9]], subject: "Q4 report and notes",
                text: "Hi Alex,\n\nAttached are the Q4 report and my notes from the review.\n\nPriya",
                attachments: [
                    FakeAttachment(filename: "Q4 report.pdf", mimeType: "application/pdf",
                                   data: Data("%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n".utf8)),
                    FakeAttachment(filename: "Заметки.txt", mimeType: "text/plain",
                                   data: Data("Пункт 1: бюджет.\nПункт 2: сроки.\n".utf8)),
                ],
                date: date, isRead: false, isFlagged: true, location: .role(.inbox), extraLabels: ["Work"])
        }

        // A remote image (and a tracking pixel).
        add { key, date in
            FakeMessage(
                key: key, from: EmailAddress(name: "Lumen Travel", email: "deals@lumen.example"),
                to: [me], subject: "Your weekend getaway awaits",
                text: "Your weekend getaway awaits. See the deals at https://lumen.example/deals",
                html: """
                <html><body>
                <p><img src="https://images.lumen.example/banner.jpg" alt="Beach at sunset" width="600"></p>
                <p>Escape to the coast this weekend — rooms from $89.</p>
                <p><a href="https://lumen.example/deals">See deals</a></p>
                <img src="https://track.lumen.example/open.gif?u=alex" width="1" height="1" alt="">
                </body></html>
                """,
                date: date, isRead: true, location: .role(.inbox),
                headerLines: FakeMessage.listHeader(id: "deals.lumen.example", links: ["mailto:unsubscribe@lumen.example?subject=unsubscribe%20deals"]))
        }

        // Non-ASCII subjects and names.
        add { key, date in
            FakeMessage(key: key, from: ivan, to: [me], subject: "Встреча в четверг — подтверждаешь?",
                        text: "Привет, Алекс!\n\nВстречаемся в четверг в 15:00? Если неудобно, предложи другое время.\n\nИван",
                        date: date, isRead: false, location: .role(.inbox))
        }
        add { key, date in
            FakeMessage(key: key, from: taro, to: [me], subject: "会議の議事録（12月）",
                        text: "アレックスさん\n\n本日の会議の議事録を共有します。ご確認ください。\n\n山田",
                        date: date, isRead: true, isFlagged: true, location: .role(.inbox))
        }
        add { key, date in
            FakeMessage(key: key, from: zoe, to: [me], subject: "Café ☕ on Friday? 🎉",
                        text: "Hey! Want to grab a coffee on Friday afternoon? My treat.\n\nZoë",
                        date: date, isRead: false, location: .role(.inbox), extraLabels: ["Personal"])
        }
        // A reply in a thread: first (newer) the reply, then (older) the original message.
        let original = messages.count + 2
        add { key, date in
            FakeMessage(key: key, from: me, to: [lena], subject: "Re: Grüße aus München",
                        text: "Danke, Lena! Bis bald.\n\nAlex",
                        date: date, location: .role(.sent), replyTo: original)
        }
        add { key, date in
            FakeMessage(key: key, from: lena, to: [me], subject: "Grüße aus München",
                        text: "Hallo Alex,\n\nviele Grüße aus München! Das Wetter ist herrlich.\n\nLena",
                        date: date, isRead: true, location: .role(.archive))
        }
    }
}
