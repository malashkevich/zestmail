import Foundation
import ZestCore

/// `users.settings.sendAs`: https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.settings.sendAs
/// Reading it is allowed with the mail scope the app has anyway (gmail.modify).
extension GmailBackend: IdentityBackend {
    public func listIdentities() async throws -> [RemoteIdentity] {
        let list: GmailSendAsList = try await get("settings/sendAs", cost: GmailCost.settings, interactive: false)
        return (list.sendAs ?? []).compactMap(\.identity)
    }
}

struct GmailSendAsList: Decodable, Sendable { var sendAs: [GmailSendAs]? }

struct GmailSendAs: Decodable, Sendable {
    var sendAsEmail: String?
    var displayName: String?
    var replyToAddress: String?
    var signature: String?
    var isPrimary: Bool?
    var isDefault: Bool?
    var verificationStatus: String?

    /// nil: Gmail would replace this address with the main one. The status is documented only for addresses the user has
    /// added, so its absence is not a refusal.
    var identity: RemoteIdentity? {
        guard let sendAsEmail, sendAsEmail.contains("@"), verificationStatus == nil || verificationStatus == "accepted" || isPrimary == true
        else { return nil }
        func text(_ value: String?) -> String? { value?.isEmpty == false ? value : nil }
        return RemoteIdentity(email: sendAsEmail, name: text(displayName), replyTo: text(replyToAddress), isDefault: isDefault ?? false,
                              isPrimary: isPrimary ?? false, signatureHTML: text(signature))
    }
}
