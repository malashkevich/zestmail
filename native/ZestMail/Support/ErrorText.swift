import ZestCore
import ZestImap
import ZestMime
import Foundation

/// Errors in plain human language.
enum ErrorText {
    /// A page that helps with an error.
    struct HelpLink: Equatable {
        var title: String
        var url: URL
    }

    static func helpLink(for error: any Error) -> HelpLink? {
        guard let error = error as? ImapSignInError, let url = error.helpURL else { return nil }
        if case .appPasswordRequired = error { return .appPassword(url) }
        return HelpLink(title: "Learn More", url: url)
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case let error as BackendError:
            switch error {
            case .authenticationRequired:
                return "Your session has expired. Please sign in again."
            case .offline:
                return "You appear to be offline. Check your connection and try again."
            case let .rateLimited(retryAfter):
                if let retryAfter, retryAfter > 0 {
                    return "The mail server is busy. Try again in \(Int(retryAfter.rounded(.up))) seconds."
                }
                return "The mail server is busy. Try again in a moment."
            case .notFound:
                return "This item no longer exists on the server."
            case let .server(status, message):
                // The server explains a refusal (4xx) itself: "Gmail API is not enabled", "the message is too
                // large".
                if (400..<500).contains(status), !message.isEmpty { return message }
                return "The mail server couldn’t complete the request (error \(status)). Try again later."
            case let .notImplemented(what):
                return "This isn’t supported yet (\(what))."
            }
        case let ImapSignInError.appPasswordRequired(_, provider, _):
            // The address of the page is a button next to the text.
            return "\(provider) doesn’t let mail apps in with your usual password. Create an app password and enter it here."
        case is MimeError:
            return "This message couldn’t be read. Its format may be damaged or unsupported."
        case let error as URLError:
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                 .timedOut, .dnsLookupFailed:
                return "You appear to be offline. Check your connection and try again."
            default:
                return error.localizedDescription
            }
        default:
            return error.localizedDescription
        }
    }
}

extension ErrorText.HelpLink {
    static func appPassword(_ url: URL) -> Self { Self(title: "Create an App Password", url: url) }
}
