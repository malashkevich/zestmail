/// What signing out would lose.
struct SignOutWarning: Equatable {
    var title: String
    var text: String

    /// - Parameters:
    ///   - unsent: drafts and messages that are not on the server.
    ///   - copies: messages that have been sent, but are not in Sent yet.
    /// - Returns: nil if there is nothing to lose.
    init?(mailbox: String, unsent: Int, copies: Int) {
        guard unsent > 0 || copies > 0 else { return nil }
        let waiting = copies == 1 ? "One sent message from \(mailbox) isn’t in the Sent folder yet."
            : "\(copies) sent messages from \(mailbox) aren’t in the Sent folder yet."
        guard unsent > 0 else {
            title = waiting
            text = "It was sent, but the server hasn’t accepted a copy. If you sign out now, the copy will be lost."
            if copies > 1 { text = "They were sent, but the server hasn’t accepted the copies. If you sign out now, the copies will be lost." }
            return
        }
        title = unsent == 1 ? "One message from \(mailbox) hasn’t reached the server."
            : "\(unsent) messages from \(mailbox) haven’t reached the server."
        text = "If you sign out now, unsent messages and drafts of this mailbox will be lost."
        if copies > 0 { text += "\n\n\(waiting) \(copies == 1 ? "Its copy" : "Their copies") will be lost too." }
    }
}
