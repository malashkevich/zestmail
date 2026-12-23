import Foundation
import Testing
import ZestCore
@testable import ZestImap

struct TimedOut: Error {}

/// Waits until the condition becomes true.
func eventually(_ what: Comment? = nil, timeout: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation,
                _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record(what ?? "condition was not met in time", sourceLocation: sourceLocation)
    throw TimedOut()
}

let start = Date(timeIntervalSince1970: 1_700_000_000)

func rfcDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
    return formatter.string(from: date)
}

func mail(_ subject: String, id: String? = nil, from: String = "Ann <ann@example.com>", to: String = "me@example.com",
          sent: Date = start, extra: String = "", text: String = "Hello") -> String {
    """
    From: \(from)
    To: \(to)
    Subject: \(subject)
    Date: \(rfcDate(sent))
    Message-ID: <\(id ?? subject.replacingOccurrences(of: " ", with: "-"))@example.com>
    \(extra)Content-Type: text/plain; charset=utf-8

    \(text)
    """
}

/// A mailbox on fake servers with a backend that talks to them through the real library.
struct Mailbox {
    let imap: FakeImapServer
    let smtp = FakeSmtpServer()
    let backend: ImapBackend
    let settings: ImapServerSettings

    static func timing() -> ImapTiming {
        var timing = ImapTiming()
        timing.reconnectBase = .milliseconds(20)
        timing.reconnectMax = .milliseconds(200)
        timing.sentCopyDelays = [.zero]
        return timing
    }

    /// - Parameter count: messages in Inbox, a minute apart; "Message 1" is the oldest, odd ones are unread.
    init(_ capabilities: [String] = FakeImapServer.everything, count: Int = 3, timing: ImapTiming = Mailbox.timing(),
         gmail: Bool = false, configure: (FakeImapServer) -> Void = { _ in }) async throws {
        imap = FakeImapServer(capabilities: capabilities)
        imap.addFolder("INBOX")
        imap.addFolder("Sent", "\\Sent")
        imap.addFolder("Drafts", "\\Drafts")
        imap.addFolder("Trash", "\\Trash")
        imap.addFolder("Archive", "\\Archive")
        imap.addFolder("Work")
        configure(imap)
        for key in 0..<count {
            let date = start.addingTimeInterval(Double(key + 1) * 60)
            imap.add(mail("Message \(key + 1)", sent: date), to: "INBOX", flags: key % 2 == 1 ? ["\\Seen"] : [], received: date)
        }
        try await imap.start()
        try await smtp.start()
        settings = ImapServerSettings(imapHost: "127.0.0.1", imapPort: imap.port, smtpHost: "127.0.0.1", smtpPort: smtp.port)
        backend = ImapBackend(credentials: ImapCredentials(email: "me@example.com", secret: .password("secret"), settings: settings),
                              transport: SwiftMailTransport(allowsPlainText: true, commandTimeout: 5), timing: timing)
    }

    func id(_ uid: Int, in folder: String = "INBOX") -> RemoteMessageID {
        ImapMessageKey(folder: folder, validity: imap.validity(folder), uid: uid).id
    }

    func cursor(_ folder: String = "INBOX") async throws -> SyncCursor {
        try await backend.changes(in: .mailbox(.init(folder)), since: nil, limit: 100).nextCursor
    }

    func changes(_ folder: String = "INBOX", since cursor: SyncCursor, limit: Int = 100) async throws -> ChangeBatch {
        try await backend.changes(in: .mailbox(.init(folder)), since: cursor, limit: limit)
    }

    func subjects(_ folder: String) -> [String] {
        imap.messages(in: folder).map { MimePart($0.raw).value("subject") ?? "" }
    }
}
