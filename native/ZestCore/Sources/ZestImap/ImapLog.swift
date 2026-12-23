import Foundation
import os

/// The module's log. Only server names, codes, counts and the kind of error get here: no passwords, addresses,
/// folder names or message text. A server's reply can quote an address, so it is not logged either.
enum ImapLog {
    private static let logger = Logger(subsystem: "app.zestmail.mac", category: "imap")

    static func event(_ message: String) { logger.notice("\(message, privacy: .public)") }
    static func failure(_ message: String) { logger.error("\(message, privacy: .public)") }

    /// The kind of an error without its details.
    static func name(_ error: any Error) -> String {
        if let failure = error as? ImapFailure { return failure.logName }
        return String(describing: type(of: error))
    }
}
