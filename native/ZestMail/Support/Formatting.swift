import ZestCore
import Foundation

enum MailFormat {
    /// The date in the list: the time for today, "Yesterday", the weekday within a week, otherwise the date.
    static func listDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return "Yesterday"
        }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                              to: calendar.startOfDay(for: now)).day,
           days >= 0, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    /// The date in the message header: in full.
    static func fullDate(_ date: Date) -> String {
        date.formatted(date: .complete, time: .shortened)
    }

    /// The date in the message card: "Monday, 21 Dec at 18:53".
    static func readerDate(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated).hour().minute())
    }

    static func addresses(_ list: [EmailAddress]) -> String {
        list.map(\.displayName).joined(separator: ", ")
    }

    /// "Name <address>" if there is a name.
    static func fullAddress(_ address: EmailAddress) -> String {
        if let name = address.name, !name.isEmpty { return "\(name) <\(address.email)>" }
        return address.email
    }

    static func byteCount(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}
