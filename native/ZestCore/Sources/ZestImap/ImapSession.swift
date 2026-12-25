import Foundation
import ZestCore

// The internal boundary with the protocol library. The backend knows only these types; the only implementation is
// `SwiftMailTransport`. UIDs are kept in `IndexSet`: it stores ranges, and mailboxes are mostly ranges.

/// Opens connections. One per process in the app, one per test in tests.
protocol ImapTransport: Sendable {
    /// Connects and logs in.
    func openMailbox(_ credentials: ImapCredentials) async throws -> any ImapSession
    /// Connects and logs in. The returned object sends one message and closes.
    func openSubmission(_ credentials: ImapCredentials) async throws -> any SmtpSession
}

/// One logged-in IMAP connection. Commands are sequential: the caller does not send the next one before the answer
/// to the previous. Every error is an `ImapFailure` or a `CancellationError`.
protocol ImapSession: Sendable {
    var features: ImapFeatures { get }
    /// What the server puts before personal folders, "INBOX." for example. Usually empty.
    var personalPrefix: String { get }
    var isAlive: Bool { get async }

    func folders() async throws -> [ImapFolderInfo]
    func createFolder(_ path: String) async throws
    /// The server renames the nested folders too (RFC 3501, 6.3.5).
    func renameFolder(_ path: String, to newPath: String) async throws
    func deleteFolder(_ path: String) async throws
    func status(_ path: String) async throws -> ImapFolderStatus

    func select(_ path: String) async throws -> ImapSelection
    /// SELECT with QRESYNC: what changed since the checkpoint. Only with `features.qresync`.
    func resync(_ path: String, uidValidity: UInt32, modSeq: UInt64) async throws -> ImapResync

    // The selected folder

    /// - Parameter uids: look only among these; nil means the whole folder.
    func search(_ query: ImapSearch, in uids: IndexSet?) async throws -> IndexSet
    /// Flags of the messages changed after `modSeq`. Only with `features.condStore`.
    func flags(changedSince modSeq: UInt64) async throws -> [Int: Set<ImapFlag>]
    func flags(of uids: IndexSet) async throws -> [Int: Set<ImapFlag>]
    /// The dates that order the list.
    func arrivals(of uids: IndexSet) async throws -> [ImapArrival]
    /// - Parameter headersOnly: ask for the plain header instead of the parsed structure. For messages whose
    ///   structure the library cannot read (`ImapFailure.malformed`).
    func messages(_ uids: IndexSet, headersOnly: Bool) async throws -> [ImapMessage]
    /// Only the fields about mailing lists.
    func listHeaders(of uids: IndexSet) async throws -> [Int: ListHeaders]
    /// The first bytes of one text part per message, still transfer-encoded. Skips what could not be read.
    func beginnings(of parts: [ImapPartRequest], limit: Int) async throws -> [Int: Data]
    func size(of uid: Int) async throws -> Int?
    func raw(_ uid: Int, timeout: Int) async throws -> Data
    func setFlags(_ flags: Set<ImapFlag>, on uids: IndexSet, add: Bool) async throws
    /// The MOVE command; only with `features.move`.
    func move(_ uids: IndexSet, to path: String) async throws -> ImapCopied?
    func copy(_ uids: IndexSet, to path: String) async throws -> ImapCopied?
    /// Only with `features.uidPlus`.
    func expunge(_ uids: IndexSet) async throws
    /// Removes everything marked deleted, not only ours.
    func expungeAll() async throws

    /// nil if the server did not say where the message landed (no UIDPLUS).
    func append(_ message: Data, to path: String, flags: Set<ImapFlag>) async throws -> ImapAppended?

    /// Waits in IDLE. true: the selected folder changed; false: `duration` passed quietly. `ImapFailure.refused` if
    /// the server has no IDLE.
    func waitForChange(upTo duration: Duration) async throws -> Bool
    func noop() async throws
    func close() async
}

extension ImapSession {
    func search(_ query: ImapSearch) async throws -> IndexSet { try await search(query, in: nil) }
}

protocol SmtpSession: Sendable {
    /// Throws `SmtpFailure`.
    func send(_ message: Data, from sender: String, to recipients: [String]) async throws
    func close() async
}

struct ImapFeatures: Sendable, Equatable {
    var move = false
    var uidPlus = false
    var condStore = false
    var qresync = false
}

enum ImapFlag: String, Sendable, Hashable, CaseIterable { case seen, answered, flagged, deleted, draft }

struct ImapFolderInfo: Sendable, Equatable {
    /// As the server spells it: modified UTF-7.
    var path: String
    var delimiter: String?
    /// The special-use role the server reports.
    var use: SpecialUse?
    var isSelectable = true

    enum SpecialUse: String, Sendable { case inbox, sent, drafts, trash, archive, junk, flagged, all }
}

struct ImapFolderStatus: Sendable, Equatable {
    var messages: Int?
    var unseen: Int?
}

struct ImapSelection: Sendable, Equatable {
    var uidValidity: UInt32
    var uidNext: Int
    var messages: Int
    /// nil: the folder keeps no modification sequences.
    var modSeq: UInt64?
}

struct ImapResync: Sendable, Equatable {
    var selection: ImapSelection
    var vanished: IndexSet
    var changed: [Int: Set<ImapFlag>]
}

struct ImapArrival: Sendable, Equatable {
    var uid: Int
    var sent: Date?
    var received: Date?
}

struct ImapMessage: Sendable, Equatable {
    var uid: Int
    var flags: Set<ImapFlag> = []
    var sent: Date?
    var received: Date?
    var size: Int?
    var subject = ""
    var from: [Address] = []
    var to: [Address] = []
    var cc: [Address] = []
    /// As in the header, with angle brackets.
    var messageID: String?
    var inReplyTo: String?
    var references: String?
    var parts: [Part] = []
    var list = ListHeaders()

    struct Address: Sendable, Equatable { var name: String?; var email: String }

    struct Part: Sendable, Equatable {
        /// "1.2"
        var section: String
        /// Lowercased, without parameters.
        var type: String
        var charset: String?
        var encoding: String?
        var isAttachment = false
        var hasFilename = false
        var size: Int?
    }
}

struct ImapPartRequest: Sendable, Equatable {
    var uid: Int
    var section: String
    var size: Int?
}

/// COPYUID: which message became which.
struct ImapCopied: Sendable, Equatable {
    var uidValidity: UInt32
    var uids: [Int: Int]
}

struct ImapAppended: Sendable, Equatable {
    var uidValidity: UInt32
    var uid: Int
}

indirect enum ImapSearch: Sendable, Equatable {
    case all, undeleted, deleted, seen, unseen, flagged, unflagged, answered
    case text(String), subject(String), from(String), to(String), cc(String)
    case header(String, String)
    /// By the day the message arrived and by its Date field. The server compares days and ignores time zones.
    case since(Date), before(Date), sentBefore(Date)
    case not(ImapSearch)
    case and([ImapSearch])
    case or(ImapSearch, ImapSearch)
}

/// What went wrong on an IMAP connection or while opening any connection.
enum ImapFailure: Error, Sendable, Equatable {
    /// The connection dropped; the command may or may not have been carried out.
    case connectionLost
    case timeout
    /// The library could not read the server's answer and closed the connection.
    case malformed
    case hostNotFound
    case unreachable
    /// No TLS on this port, or the wrong kind of it.
    case tls
    case untrustedCertificate
    /// The other side does not speak the protocol.
    case notMailServer
    /// The login was refused. The text is the server's.
    case loginRefused(String)
    /// The server asks to wait: too many connections or commands.
    case busy
    case folderMissing
    case charsetUnsupported
    case tooLarge
    /// NO or BAD to a command. The text is the server's.
    case refused(String)

    /// The session cannot be used after this.
    var breaksSession: Bool {
        switch self {
        case .connectionLost, .timeout, .malformed, .notMailServer, .busy: true
        default: false
        }
    }

    var logName: String {
        switch self {
        case .loginRefused: "loginRefused"
        case .refused: "refused"
        default: String(describing: self)
        }
    }
}

/// How sending one message ended, honestly about whether it could have gone out.
enum SmtpFailure: Error, Sendable, Equatable {
    /// Definitely not sent; can be repeated.
    case notSent
    /// Definitely not sent; the server asks to come back later (4xx).
    case later
    /// Definitely not sent and never will be. `recipient` if one address was refused.
    case rejected(code: Int, message: String, recipient: String?)
    case tooLarge(limit: Int?)
    /// The connection dropped when the message was already on its way.
    case unknown
}
