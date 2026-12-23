import Observation

/// What a mailbox is called on the screen: its address. Two mailboxes can have the same one (Google and IMAP), then
/// the provider is added. Observable: another mailbox can appear while a window is open.
@Observable @MainActor
final class MailboxName {
    let email: String
    private let provider: String
    /// Another mailbox has the same address. Set by `AppModel`.
    var isAmbiguous = false

    init(email: String, provider: String) {
        self.email = email
        self.provider = provider
    }

    /// Only if the address is not enough.
    var suffix: String? { isAmbiguous ? provider : nil }
    var text: String { suffix.map { "\(email) (\($0))" } ?? email }
}
