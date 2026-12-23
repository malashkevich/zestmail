import Foundation

/// Why a mailbox could not be connected, in words for the user.
public enum ImapSignInError: Error, Sendable, Equatable, LocalizedError {
    /// Something in the form is not filled in or is wrong.
    case invalidInput(String)
    case wrongPassword(host: String)
    /// The provider accepts only app passwords; the link is where to create one.
    case appPasswordRequired(host: String, provider: String, url: URL)
    /// The provider accepts no passwords from mail apps.
    case passwordsNotAccepted(provider: String)
    case hostNotFound(host: String)
    case unreachable(host: String, port: Int)
    case noAnswer(host: String, port: Int)
    case connectionDropped(host: String, port: Int)
    case tlsFailed(host: String, port: Int)
    case untrustedCertificate(host: String)
    case notMailServer(host: String, port: Int)
    case busy(host: String)
    case refused(host: String, reply: String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let text): text
        case .wrongPassword(let host): "\(host) didn’t accept this address and password. Is there a typo in one of them?"
        case .appPasswordRequired(_, let provider, let url):
            "\(provider) doesn’t let mail apps in with your usual password. Create an app password at \(url.absoluteString) and enter it here."
        case .passwordsNotAccepted(let provider): "\(provider) doesn’t let mail apps sign in with a password."
        case .hostNotFound(let host): "There is no server called \(host). Is the name spelled right?"
        case .unreachable(let host, let port): "\(host) isn’t accepting connections on port \(port)."
        case .noAnswer(let host, let port): "\(host) stayed silent on port \(port). The port or the security option may be wrong."
        case .connectionDropped(let host, let port): "\(host) closed the connection on port \(port). Try again a little later."
        case .tlsFailed(let host, let port):
            "The connection to \(host) on port \(port) couldn’t be encrypted. Switch between SSL/TLS and STARTTLS and try again."
        case .untrustedCertificate(let host): "The certificate of \(host) can’t be trusted. Is the server name right?"
        case .notMailServer(let host, let port): "Whatever answers at \(host) on port \(port) isn’t the mail server this app expects."
        case .busy(let host): "\(host) turns this app away for now. Wait a few minutes and try again."
        case .refused(let host, let reply): "\(host) refused with the words “\(reply)”"
        }
    }

    /// The page to offer next to the message.
    public var helpURL: URL? {
        if case .appPasswordRequired(_, _, let url) = self { return url }
        return nil
    }

    init(_ failure: ImapFailure, host: String, port: Int) {
        switch failure {
        case .loginRefused:
            let provider = ImapProvider.byHost(host)
            if let provider, !provider.acceptsPasswords { self = .passwordsNotAccepted(provider: provider.name) }
            else if let provider, let url = provider.hint.appPasswordURL { self = .appPasswordRequired(host: host, provider: provider.name, url: url) }
            else { self = .wrongPassword(host: host) }
        case .hostNotFound: self = .hostNotFound(host: host)
        case .unreachable: self = .unreachable(host: host, port: port)
        case .timeout: self = .noAnswer(host: host, port: port)
        case .connectionLost: self = .connectionDropped(host: host, port: port)
        case .tls: self = .tlsFailed(host: host, port: port)
        case .untrustedCertificate: self = .untrustedCertificate(host: host)
        case .busy: self = .busy(host: host)
        case .refused(let reply) where !reply.isEmpty: self = .refused(host: host, reply: reply)
        case .refused, .notMailServer, .malformed, .folderMissing, .charsetUnsupported, .tooLarge: self = .notMailServer(host: host, port: port)
        }
    }
}
