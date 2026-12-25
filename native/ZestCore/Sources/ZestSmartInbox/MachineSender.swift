import Foundation

/// Addresses that a program writes from. The only list of them, add new ones here.
///
/// A shared address that people answer from ("info", "hello", "office", "sales", "team") is not one: mail from a person among
/// the notifications is worse than a notification among people.
enum MachineSender {
    /// Names made only of these: "billing", "account-security", "order_updates". Digits at the end of a word do not count.
    private static let names: Set<String> = [
        // Support desks: the first answer always comes from a ticket robot.
        "support", "help", "desk", "helpdesk", "servicedesk", "ticket", "tickets", "cases", "customer", "customerservice", "customersupport",
        // Money.
        "billing", "invoice", "invoices", "invoicing", "payment", "payments", "payroll", "receipt", "receipts", "statement", "statements",
        // Purchases and trips.
        "order", "orders", "shipping", "shipment", "shipments", "delivery", "deliveries", "tracking", "returns",
        "booking", "bookings", "reservation", "reservations", "checkin",
        // Accounts and services.
        "account", "accounts", "security", "verify", "verification", "confirm", "confirmation", "confirmations", "login", "signin",
        "password", "service", "system", "admin", "root", "daemon", "postmaster", "webmaster", "hostmaster", "server", "cron", "status",
        "monitoring", "calendar", "reminder", "reminders", "update", "updates", "report", "reports", "digest", "news", "newsletter",
        // A service that passes on what somebody wrote: "reply+a1b2@".
        "reply", "replies",
    ]

    /// One of these anywhere in the name is enough: "calendar-notification", "orders-noreply", "ship.alerts".
    private static let words: Set<String> = [
        "noreply", "donotreply", "notification", "notifications", "notify", "notifier", "notice", "notices", "alert", "alerts",
        "mailer", "automailer", "automated", "autoconfirm", "autoreply", "autoresponder", "bounce", "bounces", "bot", "robot", "unattended",
    ]

    /// The part of a domain that only sends: "ann@notifications.example.com".
    private static let hosts: Set<String> = ["notification", "notifications", "notify", "noreply", "no-reply", "alerts", "bounce", "bounces", "mailer"]

    /// - Parameter address: in lowercase.
    static func matches(_ address: String) -> Bool {
        if isAutomated(address) { return true }
        guard let at = address.lastIndex(of: "@") else { return false }
        if address[address.index(after: at)...].split(separator: ".").dropLast(2).contains(where: { hosts.contains(String($0)) }) { return true }
        // What is after "+" is a tag: "billing+42".
        let parts = address[..<at].prefix { $0 != "+" }.split { "._-".contains($0) }.map(trimmed).filter { !$0.isEmpty }
        if !parts.isEmpty, parts.allSatisfy(names.contains) || names.contains(parts.joined()) { return true }
        // "no-reply" and "do_not_reply" in the middle of a name are two or three parts.
        return parts.indices.contains { index in
            words.contains(parts[index]) || (parts[index] == "reply" && index > 0 && ["no", "not"].contains(parts[index - 1]))
        }
    }

    /// "alerts2" is "alerts".
    private static func trimmed(_ part: Substring) -> String {
        var part = part
        while part.last?.isNumber == true { part.removeLast() }
        return String(part)
    }
}

/// `/^(?:no[._-]?reply|do[._-]?not[._-]?reply|mailer-daemon)(?:[+@._-]|$)/` on a lowercase address. Mail from these is never
/// raised for the correspondence with them.
func isAutomated(_ sender: String) -> Bool {
    [["no", "reply"], ["do", "not", "reply"], ["mailer-daemon"]].contains { parts in
        var rest = sender[...]
        for (index, part) in parts.enumerated() {
            if index > 0, let next = rest.first, "._-".contains(next) { rest.removeFirst() }
            guard rest.hasPrefix(part) else { return false }
            rest.removeFirst(part.count)
        }
        return rest.first.map { "+@._-".contains($0) } ?? true
    }
}
