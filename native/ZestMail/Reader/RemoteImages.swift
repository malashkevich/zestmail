import Foundation
import Observation

/// Whose remote images are shown without asking. One per mailbox: every open message and the settings window share it.
@Observable @MainActor
final class RemoteImages {
    /// Senders the user trusts, in alphabetical order. Remembered between launches.
    private(set) var senders: [String]
    /// Open messages have to be prepared again.
    @ObservationIgnored var onChange: () -> Void = {}

    private let settings: MailboxSettings
    private let preferences: PreferencesModel

    init(settings: MailboxSettings, preferences: PreferencesModel) {
        self.settings = settings
        self.preferences = preferences
        senders = settings.strings(.remoteImageSenders).sorted()
    }

    /// Everyone's, except in Junk.
    var showsAll: Bool { preferences.value.showsRemoteImages }

    func trusts(_ sender: String) -> Bool { senders.contains(sender) }

    func setTrusted(_ sender: String, _ isTrusted: Bool) {
        guard isTrusted != trusts(sender) else { return }
        senders = isTrusted ? (senders + [sender]).sorted() : senders.filter { $0 != sender }
        settings.set(senders, for: .remoteImageSenders)
        onChange()
    }
}
