import Foundation

extension EventDraft {
    /// An event about a message, with everyone in the conversation as its guests. The notes stay empty: a message may hold
    /// what its other readers must not see.
    /// - Parameters:
    ///   - own: every address of the owner. They are not guests of their own event.
    ///   - time: the caller's choice; the message says nothing reliable about it.
    public init(subject: String, from: [EmailAddress], to: [EmailAddress], cc: [EmailAddress] = [], own: [String], time: EventTime) {
        var seen = Set(own.map(MessageGuests.key))
        let guests = (from + to + cc).compactMap { person -> EventAttendee? in
            let email = person.email.trimmingCharacters(in: .whitespacesAndNewlines)
            // An address that cannot be invited would only keep the event from being saved.
            guard EmailAddress(email: email).isValid, !MessageGuests.isUnattended(email), seen.insert(MessageGuests.key(email)).inserted else { return nil }
            return EventAttendee(email: email, name: person.name.flatMap { $0.isEmpty ? nil : $0 })
        }
        self.init(title: MessageGuests.title(subject), time: time, attendees: guests)
    }
}

private enum MessageGuests {
    /// English and Russian; the counter of `Re[2]:` belongs to the prefix.
    private static let prefixes: Set<String> = ["re", "fwd", "fw", "отв", "пер", "на"]
    private static let unattended = ["noreply", "donotreply", "dontreply", "mailerdaemon"]

    static func key(_ email: String) -> String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// The subject without the marks of replies and forwards, however many there are.
    static func title(_ subject: String) -> String {
        var rest = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        while let colon = rest.firstIndex(of: ":") {
            var word = rest[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if word.hasSuffix("]"), let open = word.lastIndex(of: "["), word[word.index(after: open)...].dropLast().allSatisfy(\.isNumber) {
                word = word[..<open].trimmingCharacters(in: .whitespaces)
            }
            guard prefixes.contains(word) else { break }
            rest = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rest
    }

    /// Nobody reads what is sent there: `no-reply@`, `billing.noreply@`, `noreply+123@`.
    static func isUnattended(_ email: String) -> Bool {
        let name = email.prefix { $0 != "@" }.lowercased().filter { !"-_.".contains($0) }
        return unattended.contains { name.contains($0) } || name == "postmaster"
    }
}
