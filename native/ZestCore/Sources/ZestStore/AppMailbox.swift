import Foundation

/// The container the app itself keeps on the server: snoozed conversations wait there. It is an ordinary label or folder,
/// `ZestMail/Snoozed`, so in other mail apps it is visible and its messages are not lost.
public enum AppMailbox {
    public static let parentName = "ZestMail"
    public static let snoozedName = "Snoozed"
    /// Where one folder cannot be inside another.
    public static let flatName = "ZestMail Snoozed"

    public static func snoozed(in mailboxes: [MailboxItem]) -> MailboxItem? {
        let user = mailboxes.filter { $0.role == nil }
        let parents = Set(user.filter { $0.name == parentName && $0.parentID == nil }.map(\.id))
        return user.first { $0.name == snoozedName && $0.parentID.map(parents.contains) == true }
            // With the outer label gone the name is a whole path.
            ?? user.first { $0.parentID == nil && [flatName, "\(parentName)/\(snoozedName)"].contains($0.name) }
    }

    /// What does not belong among the user's own folders and labels.
    public static func hidden(in mailboxes: [MailboxItem]) -> Set<MailboxID> {
        guard let snoozed = snoozed(in: mailboxes) else { return [] }
        guard let parent = snoozed.parentID, !mailboxes.contains(where: { $0.parentID == parent && $0.id != snoozed.id }) else { return [snoozed.id] }
        return [snoozed.id, parent]
    }
}
