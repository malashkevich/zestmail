import AppKit
import ImageIO
import SwiftUI
import ZestCore

/// Pictures of people and companies from the web, small.
enum Pictures {
    /// The photo at the address. What the cache holds is used while it is fresh, and also when there is no network.
    static func photo(at url: URL) async -> CGImage? {
        for policy in [URLRequest.CachePolicy.useProtocolCachePolicy, .returnCacheDataDontLoad] {
            var request = URLRequest(url: url, cachePolicy: policy)
            request.httpShouldHandleCookies = false
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true else { continue }
            if let image = await thumbnail(data) { return image }
        }
        return nil
    }

    /// They come in any size and are shown small.
    @concurrent static func thumbnail(_ data: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 128,
        ] as CFDictionary)
    }
}

/// The owner of a mailbox: their photo; until it is there, or without one, the initials like everybody else's.
struct AccountAvatar: View {
    let session: MailSession
    let size: CGFloat

    var body: some View {
        if let photo = session.senders.photo {
            Image(nsImage: photo)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            SenderAvatar(address: EmailAddress(name: session.senders.settings.accountName, email: session.email), size: size)
        }
    }
}
