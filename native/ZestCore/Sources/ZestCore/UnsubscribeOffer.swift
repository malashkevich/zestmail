import Foundation

/// How to leave the mailing list a message came from.
public struct UnsubscribeOffer: Sendable, Hashable, Codable {
    /// Whether the sender's server can be asked with one POST request (RFC 8058).
    public enum OneClick: String, Sendable, Codable {
        case unavailable
        /// Nobody confirmed that the sender itself made the offer.
        case unverified
        case verified
    }

    /// What will happen when the user unsubscribes.
    public enum Method: Sendable, Hashable {
        /// A POST request. `needsConfirmation`: show the host and ask first.
        case oneClick(URL, needsConfirmation: Bool)
        /// A message to the address of the `mailto:` link. Always after a confirmation that shows the address.
        case mail(URL)
        /// A page in the browser; what happens there is not known.
        case page(URL)
    }

    /// The page, and the address for the POST request.
    public var web: URL?
    /// A `mailto:` link.
    public var mail: URL?
    public var oneClick: OneClick
    /// `List-Id`, lowercase.
    public var listID: String?

    public init(web: URL? = nil, mail: URL? = nil, oneClick: OneClick = .unavailable, listID: String? = nil) {
        self.web = web; self.mail = mail; self.oneClick = oneClick; self.listID = listID
    }

    /// The quickest way that is safe. nil if there is nothing to use.
    public var method: Method? {
        if let web, web.scheme?.lowercased() == "https", oneClick != .unavailable {
            return .oneClick(web, needsConfirmation: oneClick != .verified)
        }
        if let mail { return .mail(mail) }
        return web.map(Method.page)
    }
}
