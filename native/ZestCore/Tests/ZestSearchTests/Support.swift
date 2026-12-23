import Foundation
import ZestCore
@testable import ZestSearch

let me = "me@example.org"

func date(_ day: String) -> Date { try! Date(day + "T00:00:00Z", strategy: .iso8601) }
func january(_ day: Int) -> Date { date("2026-01-01").addingTimeInterval(Double(day - 1) * 86_400) }

/// `id` includes the folder and UIDVALIDITY: the adapter builds it this way, and `mailRowKey` of the original
/// behaves this way.
func rowID(_ folder: String, _ version: String?, _ id: String) -> RemoteMessageID {
    RemoteMessageID("\(folder):\(version ?? ""):\(id)")
}

/// The number of the message inside the folder.
func number(_ message: SearchableMessage?) -> String? {
    message.map { String($0.id.rawValue.split(separator: ":", omittingEmptySubsequences: false).last!) }
}

func letter(from: String, to: String, _ day: String = "2026-01-01") -> SearchableMessage {
    SearchableMessage(id: RemoteMessageID("\(from)>\(to)@\(day)"), from: [EmailAddress(email: from)],
                      to: [EmailAddress(email: to)], date: date(day))
}

func emails(_ addresses: [EmailAddress]) -> [String] { addresses.map(\.email) }
