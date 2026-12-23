import Foundation

// The second demo mailbox: another owner, other people, other containers. Nothing in it can be mistaken for
// `FakeDataset.sample()`, so a message shown in the wrong mailbox is noticed at once.

extension FakeDataset {
    /// The demo mailboxes for several accounts at once: the work one and the personal one.
    public static func demoMailboxes(now: Date = Date()) -> [FakeDataset] { [sample(now: now), personal(now: now)] }

    /// A deterministic personal mailbox of about 30 messages. Dates count back from `now`.
    public static func personal(now: Date = Date()) -> FakeDataset {
        let me = EmailAddress(name: "Alex Morgan", email: "alex.morgan@home.example")
        let mum = EmailAddress(name: "Helen Morgan", email: "helen@family.example")
        let ben = EmailAddress(name: "Ben Morgan", email: "ben@family.example")
        let nina = EmailAddress(name: "Nina Costa", email: "nina.costa@example.pt")
        let olga = EmailAddress(name: "Ольга Смирнова", email: "olga@example.ru")
        let club = EmailAddress(name: "Riverside Running Club", email: "hello@riverside-run.example")
        let library = EmailAddress(name: "City Library", email: "noreply@library.example")
        let airline = EmailAddress(name: "Skylark Airlines", email: "bookings@skylark.example")
        let shop = EmailAddress(name: "Green Pantry", email: "orders@greenpantry.example")
        let landlord = EmailAddress(name: "Marcus Webb", email: "marcus@webb-lettings.example")

        var messages: [FakeMessage] = []
        var minutesAgo = 12
        // Keys do not overlap with the sample set: Message-IDs are built from them.
        func add(_ from: EmailAddress, _ subject: String, _ text: String, to: [EmailAddress]? = nil, html: String? = nil,
                 attachments: [FakeAttachment] = [], unread: Bool = false, flagged: Bool = false,
                 in location: FakeLocation = .role(.inbox), labels: [String] = [], replyTo: Int? = nil) {
            messages.append(FakeMessage(
                key: 1001 + messages.count, from: from, to: to ?? [me], subject: subject, text: text, html: html,
                attachments: attachments, date: now.addingTimeInterval(TimeInterval(-minutesAgo * 60)),
                isRead: !unread, isFlagged: flagged, location: location, extraLabels: labels, replyTo: replyTo))
            // Uneven steps, the same on every launch.
            minutesAgo += 190 + (messages.count * 137) % 900
        }

        add(mum, "Sunday lunch?", "Hi love,\n\nAre you coming on Sunday? Dad is making the lamb. Bring Ben if he is free.\n\nMum",
            unread: true, labels: ["Family"])
        add(airline, "Your trip to Lisbon: check-in is open", "Check-in for flight SK 482 to Lisbon is open.\n\nSeat 14A. The boarding pass is attached.",
            html: """
            <html><body style="font-family: -apple-system, sans-serif">
            <h2 style="color:#1d6fa5">Check-in is open</h2>
            <p>Flight <b>SK 482</b> to Lisbon, seat 14A.</p>
            <p><a href="https://skylark.example/checkin">Check in online</a></p>
            </body></html>
            """,
            attachments: [FakeAttachment(filename: "Boarding pass.txt", mimeType: "text/plain", data: Data("SK 482 LIS 14A\n".utf8))],
            unread: true, flagged: true, labels: ["Travel"])
        add(club, "Saturday long run: new route", "Morning all,\n\nWe meet at the boathouse at 8:30. The route is 16 km along the river, with a coffee stop.",
            unread: true)
        // A reply in a thread: first (newer) the reply, then (older) the original message.
        add(me, "Re: Keys to the flat in Alfama", "Thank you, Nina! We land at noon and will come straight over.\n\nAlex",
            to: [nina], in: .role(.sent), replyTo: 1005)
        add(nina, "Keys to the flat in Alfama", "Olá Alex,\n\nThe keys are in the lockbox by the blue door. I will send the code on the day.\n\nNina",
            labels: ["Travel"])
        add(shop, "Your veg box is on its way", "Your order 20418 arrives tomorrow between 9 and 11.\n\nLeeks, squash, chard, apples.")
        add(olga, "Фотографии с дачи", "Привет!\n\nНаконец разобрала летние фотографии, посмотри, какие яблоки были.\n\nОльга", flagged: true)
        add(library, "Two books are due on Friday", "The Left Hand of Darkness\nA Field Guide to Getting Lost\n\nRenew online or return them to any branch.", unread: true)
        add(ben, "Guitar", "Can I borrow the acoustic for a couple of weeks? I promise to change the strings.", labels: ["Family"])
        add(me, "Re: Guitar", "Sure, pick it up any evening.", to: [ben], in: .role(.sent), replyTo: 1009)
        add(landlord, "Boiler service on the 14th", "Hello Alex,\n\nThe engineer comes on the 14th between 10 and 12. Someone needs to be in.\n\nMarcus", flagged: true)
        add(club, "Membership renewed", "Thanks for staying with us for another year. See you on the river.", in: .role(.archive))
        add(mum, "Apple cake recipe", "200 g flour, 150 g butter, 3 eggs, 4 apples. Bake for 50 minutes. Do not open the oven!", in: .user("Family"))
        add(airline, "Booking confirmed: Lisbon", "Two travellers, flights SK 482 and SK 483. Total paid: 318.40.", in: .user("Travel"))
        add(nina, "Where to eat in Lisbon", "Try the small place on the corner for grilled sardines, and get there before eight.", in: .user("Travel/Lisbon"))
        add(shop, "Receipt for order 20377", "Total 24.60. Paid by card.", in: .role(.archive))
        add(me, "Running shoes size", "Do you still have the blue ones in a 43?", to: [club], in: .role(.sent))
        add(me, "Birthday plan for Mum", "Ideas so far: the botanical garden, then dinner at home. Need to ask Ben about", to: [ben], in: .role(.drafts))
        add(library, "Your reservation is ready", "The Dispossessed is waiting for you at the front desk until Tuesday.", in: .role(.archive))
        add(olga, "Рецепт варенья", "Килограмм яблок, 600 г сахара, один лимон. Варить на маленьком огне.", in: .role(.archive))
        add(ben, "Photos from the lake", "The good ones are from the second day. Ignore the one with the canoe.", labels: ["Family"])
        add(landlord, "Rent receipt", "Received with thanks.\n\nMarcus", in: .role(.archive))
        add(EmailAddress(name: "Lucky Draw", email: "winner@luckydraw.example"), "You have won a cruise!!!",
            "Claim your prize within 24 hours.", unread: true, in: .role(.junk))
        add(shop, "We miss you: 10% off", "Come back for a winter box.", in: .role(.trash))
        add(club, "Race photos", "The photographer has uploaded the pictures from the autumn 10K. Your number was 218.")
        add(mum, "Grandpa's letters", "I found a whole box of them in the attic. We should scan them together.", in: .user("Family"))
        add(nina, "Tram 28", "Take it early in the morning, before the crowds.", in: .user("Travel/Lisbon"))
        add(library, "New opening hours", "From next month the central branch is open until 21:00 on weekdays.")

        return FakeDataset(owner: me, userMailboxes: ["Family", "Travel", "Travel/Lisbon"], messages: messages)
    }
}
