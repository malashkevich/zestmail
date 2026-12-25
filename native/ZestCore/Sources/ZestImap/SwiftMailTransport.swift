import Foundation
import Logging
import SwiftMail
import ZestCore

// The only place that knows the protocol library. Its connections never reconnect on their own: a command must not
// run in a session where the backend has not selected a folder.

struct SwiftMailTransport: ImapTransport {
    /// Tests talk to a server on this computer without encryption.
    var allowsPlainText = false
    /// The shortest time to wait for any answer, seconds.
    var commandTimeout = 30

    /// SwiftMail logs through swift-log, which by default prints to stderr, and its messages can contain addresses
    /// and folder names. Nothing else in the app uses swift-log.
    private static let silenceLibraryLog: Void = LoggingSystem.bootstrap { _ in SwiftLogNoOpLogHandler() }

    private func security(_ security: ImapSecurity) -> MailTransportSecurity {
        if allowsPlainText { return .plainText }
        return security == .tls ? .implicitTLS : .startTLS
    }

    /// A server on this computer (Proton Mail Bridge) signs its own certificate, and the connection does not leave
    /// the computer.
    private func verification(_ host: String) -> MailCertificateVerificationPolicy {
        ["localhost", "127.0.0.1", "::1"].contains(host.lowercased()) ? .noVerification : .fullVerification
    }

    func openMailbox(_ credentials: ImapCredentials) async throws -> any ImapSession {
        _ = Self.silenceLibraryLog
        let settings = credentials.settings
        // 16 MB for one response: a search in a large mailbox answers with one long line
        let server = IMAPServer(host: settings.imapHost, port: settings.imapPort, transportSecurity: security(settings.imapSecurity),
                                certificateVerificationPolicy: verification(settings.imapHost),
                                responseBufferLimit: 16 << 20, minimumCommandTimeoutSeconds: commandTimeout)
        do {
            await server.setReconnectsInsideCommands(false)
            // Some providers (163.com) refuse clients that do not introduce themselves
            await server.setClientIdentification(Identification(name: "ZestMail"))
            try await server.connect()
            switch credentials.secret {
            case .password(let password): try await server.login(username: credentials.username, password: password)
            case .accessToken(let token): try await server.authenticateXOAUTH2(email: credentials.username, accessToken: token)
            }
            return await SwiftMailSession(server: server)
        } catch {
            try? await server.disconnect()
            throw LibraryError.whileOpening(error)
        }
    }

    func openSubmission(_ credentials: ImapCredentials) async throws -> any SmtpSession {
        _ = Self.silenceLibraryLog
        let settings = credentials.settings
        let server = SMTPServer(host: settings.smtpHost, port: settings.smtpPort, transportSecurity: security(settings.smtpSecurity),
                                certificateVerificationPolicy: verification(settings.smtpHost),
                                // The name of the computer is nobody's business
                                clientIdentity: "[127.0.0.1]")
        do {
            try await server.connect()
            switch credentials.secret {
            case .password(let password): try await server.login(username: credentials.username, password: password)
            case .accessToken(let token): try await server.authenticateXOAUTH2(email: credentials.username, accessToken: token)
            }
            return SwiftMailSubmission(server: server)
        } catch {
            try? await server.disconnect()
            throw LibraryError.whileOpening(error)
        }
    }
}

// MARK: - IMAP

private final class SwiftMailSession: ImapSession {
    let server: IMAPServer
    let features: ImapFeatures
    let personalPrefix: String

    init(server: IMAPServer) async {
        self.server = server
        var features = ImapFeatures()
        features.move = await server.supportsMove
        features.uidPlus = await server.supportsUIDPlus
        features.condStore = await server.supportsCondStore
        // ENABLE is allowed only before the first SELECT
        if await server.supportsQResync, let enabled = try? await server.enable([.qresync]) {
            features.qresync = enabled.contains(.qresync)
            features.condStore = features.condStore || features.qresync
        }
        self.features = features
        personalPrefix = await server.namespaces?.personal.first?.prefix ?? ""
    }

    var isAlive: Bool { get async { await server.isConnected } }

    private func run<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            throw LibraryError.whileRunning(error, connected: await server.isConnected)
        }
    }

    func folders() async throws -> [ImapFolderInfo] {
        try await run {
            try await server.listMailboxes().map { info in
                let uses: [(Mailbox.Info.Attributes, ImapFolderInfo.SpecialUse)] = [
                    (.inbox, .inbox), (.sent, .sent), (.drafts, .drafts), (.trash, .trash), (.archive, .archive),
                    (.junk, .junk), (.flagged, .flagged), (.all, .all),
                ]
                return ImapFolderInfo(path: info.name, delimiter: info.hierarchyDelimiter,
                                      use: uses.first { info.attributes.contains($0.0) }?.1, isSelectable: info.isSelectable)
            }
        }
    }

    func createFolder(_ path: String) async throws { try await run { try await server.createMailbox(path) } }
    func renameFolder(_ path: String, to newPath: String) async throws {
        try await run { try await server.renameMailbox(path, to: newPath) }
    }
    func deleteFolder(_ path: String) async throws { try await run { try await server.deleteMailbox(path) } }

    func status(_ path: String) async throws -> ImapFolderStatus {
        try await run {
            let status = try await server.mailboxStatus(path)
            return ImapFolderStatus(messages: status.messageCount, unseen: status.unseenCount)
        }
    }

    private func selection(_ selection: Mailbox.Selection) -> ImapSelection {
        ImapSelection(uidValidity: selection.uidValidity.value, uidNext: Int(selection.uidNext.value),
                      messages: selection.messageCount, modSeq: selection.highestModificationSequenceValue)
    }

    func select(_ path: String) async throws -> ImapSelection {
        try await run { selection(try await server.selectMailbox(path, enablingCondStore: features.condStore)) }
    }

    func resync(_ path: String, uidValidity: UInt32, modSeq: UInt64) async throws -> ImapResync {
        try await run {
            let result = try await server.selectMailbox(path, resyncingFromUIDValidity: uidValidity, modificationSequence: modSeq)
            return ImapResync(selection: selection(result.selection),
                              vanished: indexSet(result.vanishedEarlier).union(indexSet(result.vanished)),
                              changed: Dictionary(uniqueKeysWithValues: result.changedFlags.map { (Int($0.key.value), knownFlags($0.value)) }))
        }
    }

    func search(_ query: ImapSearch, in uids: IndexSet?) async throws -> IndexSet {
        if let uids, uids.isEmpty { return IndexSet() }
        return try await run {
            let result: ExtendedSearchResult<UID> = try await server.extendedSearch(identifierSet: uids.map(uidSet), criteria: [criteria(query)])
            return result.all.map(indexSet) ?? IndexSet()
        }
    }

    func flags(changedSince modSeq: UInt64) async throws -> [Int: Set<ImapFlag>] {
        try await run {
            let changed = try await server.fetchFlagsChangedSince(UIDSet(UID(1)...), modificationSequence: modSeq)
            return Dictionary(changed.map { (Int($0.uid.value), knownFlags($0.flags)) }, uniquingKeysWith: { $1 })
        }
    }

    /// The library looks up every answer in a list, so large requests are split.
    private func infos(_ uids: IndexSet, _ options: FetchMessageInfoOptions, fields: [String]? = nil, chunk: Int = 500) async throws -> [MessageInfo] {
        var found: [MessageInfo] = []
        for part in uids.chunked(chunk) {
            found += try await run { try await server.fetchMessageInfosBulk(using: uidSet(part), options: options, headerFields: fields) }
        }
        // A server may add news about other messages to its answer
        return found.filter { $0.uid.map { uids.contains(Int($0.value)) } ?? false }
    }

    func flags(of uids: IndexSet) async throws -> [Int: Set<ImapFlag>] {
        let infos = try await infos(uids, .uidFlagsOnly)
        return Dictionary(infos.map { (Int($0.uid!.value), knownFlags($0.flags)) }, uniquingKeysWith: { $1 })
    }

    func arrivals(of uids: IndexSet) async throws -> [ImapArrival] {
        try await infos(uids, .internalDate, fields: ["Date"]).map {
            ImapArrival(uid: Int($0.uid!.value), sent: $0.date, received: $0.internalDate)
        }
    }

    func messages(_ uids: IndexSet, headersOnly: Bool) async throws -> [ImapMessage] {
        let options: FetchMessageInfoOptions = headersOnly
            ? [.internalDate, .flags, .size] : [.internalDate, .flags, .size, .envelope, .bodyStructure]
        let fields = headersOnly
            ? ["Date", "Subject", "From", "To", "Cc", "Message-ID", "In-Reply-To", "References"] : ["References"]
        return try await infos(uids, options, fields: fields + ListHeaders.fields, chunk: 50).map(message)
    }

    func listHeaders(of uids: IndexSet) async throws -> [Int: ListHeaders] {
        let infos = try await infos(uids, .internalDate, fields: ListHeaders.fields)
        return Dictionary(infos.map { (Int($0.uid!.value), list($0)) }, uniquingKeysWith: { $1 })
    }

    private func list(_ info: MessageInfo) -> ListHeaders {
        ListHeaders { name in (info.additionalHeaderFields ?? []).filter { $0.name == name.lowercased() }.map(\.value) }
    }

    private func message(_ info: MessageInfo) -> ImapMessage {
        func addresses(_ entries: [AddressListEntry]) -> [ImapMessage.Address] {
            entries.mailboxes.map { .init(name: $0.name, email: $0.address) }
        }
        var message = ImapMessage(uid: Int(info.uid!.value))
        message.flags = knownFlags(info.flags)
        message.sent = info.date; message.received = info.internalDate; message.size = info.size
        message.subject = info.subject ?? ""
        message.from = addresses(info.fromAddresses); message.to = addresses(info.toAddresses); message.cc = addresses(info.ccAddresses)
        message.messageID = info.messageId?.description
        message.inReplyTo = info.inReplyTo?.description
        message.references = info.references?.map(\.description).joined(separator: " ")
        message.list = list(info)
        message.parts = info.parts.map { part in
            ImapMessage.Part(section: part.section.description,
                             type: (part.contentType.split(separator: ";").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces).lowercased(),
                             charset: part.declaredCharset, encoding: part.encoding,
                             isAttachment: part.disposition?.lowercased().hasPrefix("attachment") == true,
                             hasFilename: part.filename?.isEmpty == false, size: part.size)
        }
        return message
    }

    func beginnings(of parts: [ImapPartRequest], limit: Int) async throws -> [Int: Data] {
        // The library reads a range only one message at a time, but whole parts in one burst: small ones go whole
        let wholeLimit = 16 << 10
        let small = parts.filter { $0.size.map { $0 <= wholeLimit } ?? false }
        var found: [Int: Data] = [:]
        if !small.isEmpty {
            do {
                let requests = small.map { (uid: UID($0.uid), section: Section($0.section)) }
                for (uid, data) in try await run({ try await server.fetchPartsPipelined(parts: requests) }) {
                    found[Int(uid.value)] = data.first?.data
                }
            } catch let failure as ImapFailure where !failure.breaksSession {}
        }
        for part in parts where found[part.uid] == nil && !small.contains(part) {
            do {
                found[part.uid] = try await run {
                    try await server.fetchPart(section: Section(part.section), of: UID(part.uid), offset: 0, count: limit)
                }
            } catch let failure as ImapFailure where !failure.breaksSession {}
        }
        return found
    }

    func size(of uid: Int) async throws -> Int? { try await infos(IndexSet(integer: uid), .size).first?.size }

    func raw(_ uid: Int, timeout: Int) async throws -> Data {
        try await run { try await server.fetchRawMessage(identifier: UID(uid), timeoutSeconds: timeout) }
    }

    func setFlags(_ flags: Set<ImapFlag>, on uids: IndexSet, add: Bool) async throws {
        for part in uids.chunked(500) {
            try await run { try await server.store(flags: flags.map(libraryFlag), on: uidSet(part), operation: add ? .add : .remove) }
        }
    }

    private func copied(_ copy: CopyUID?) -> ImapCopied? {
        copy.map { copy in
            ImapCopied(uidValidity: copy.destinationUIDValidity.value,
                       uids: Dictionary(copy.mapping.map { (Int($0.source.value), Int($0.destination.value)) }, uniquingKeysWith: { $1 }))
        }
    }

    func move(_ uids: IndexSet, to path: String) async throws -> ImapCopied? {
        try await run {
            do {
                return copied(try await server.move(messages: uidSet(uids), to: path, fallback: .disabled))
            } catch IMAPError.malformedCopyUIDAfterTaggedOK {
                return nil // Moved; only the server's account of it is unreadable
            }
        }
    }

    func copy(_ uids: IndexSet, to path: String) async throws -> ImapCopied? {
        try await run {
            do {
                return copied(try await server.copy(messages: uidSet(uids), to: path))
            } catch IMAPError.malformedCopyUIDAfterTaggedOK {
                return nil
            }
        }
    }

    func expunge(_ uids: IndexSet) async throws { try await run { try await server.expunge(messages: uidSet(uids)) } }
    func expungeAll() async throws { try await run { try await server.expunge() } }

    func append(_ message: Data, to path: String, flags: Set<ImapFlag>) async throws -> ImapAppended? {
        try await run {
            let result = try await server.append(rawMessage: message, to: path, flags: flags.map(libraryFlag), internalDate: nil)
            guard let validity = result.uidValidity, let uid = result.firstUID else { return nil }
            return ImapAppended(uidValidity: validity.value, uid: Int(uid.value))
        }
    }

    func waitForChange(upTo duration: Duration) async throws -> Bool {
        try await run {
            let events = try await server.idle()
            let changed = await withTaskGroup(of: Bool?.self) { group in
                group.addTask {
                    for await event in events {
                        switch event {
                        case .exists, .expunge, .vanished, .fetch, .fetchUID: return true
                        case .bye: return nil
                        case .recent, .flags, .alert, .capability: continue
                        }
                    }
                    return nil
                }
                group.addTask {
                    try? await Task.sleep(for: duration)
                    return false
                }
                defer { group.cancelAll() }
                return await group.next() ?? nil
            }
            try Task.checkCancellation()
            // The stream ended by itself: the connection is gone
            guard let changed else { throw ImapFailure.connectionLost }
            try await server.done()
            return changed
        }
    }

    func noop() async throws { _ = try await run { try await server.noop() } }
    func close() async { try? await server.disconnect() }
}

private func uidSet(_ uids: IndexSet) -> UIDSet {
    var set = UIDSet()
    for range in uids.rangeView { set.insert(range: UID(range.lowerBound)...UID(range.upperBound - 1)) }
    return set
}

private func indexSet(_ set: UIDSet) -> IndexSet {
    set.ranges.reduce(into: IndexSet()) { $0.insert(integersIn: $1) }
}

private func knownFlags(_ flags: [Flag]) -> Set<ImapFlag> {
    Set(flags.compactMap { flag in
        switch flag {
        case .seen: .seen
        case .answered: .answered
        case .flagged: .flagged
        case .deleted: .deleted
        case .draft: .draft
        case .custom: nil
        }
    })
}

private func libraryFlag(_ flag: ImapFlag) -> Flag {
    switch flag {
    case .seen: .seen
    case .answered: .answered
    case .flagged: .flagged
    case .deleted: .deleted
    case .draft: .draft
    }
}

private func criteria(_ query: ImapSearch) -> SearchCriteria {
    switch query {
    case .all: .all
    case .undeleted: .undeleted
    case .deleted: .deleted
    case .seen: .seen
    case .unseen: .unseen
    case .flagged: .flagged
    case .unflagged: .unflagged
    case .answered: .answered
    case .text(let text): .text(text)
    case .subject(let text): .subject(text)
    case .from(let text): .from(text)
    case .to(let text): .to(text)
    case .cc(let text): .cc(text)
    case .header(let name, let value): .header(name, value)
    case .since(let date): .since(date)
    case .before(let date): .before(date)
    case .sentBefore(let date): .sentBefore(date)
    case .not(let part): .not(criteria(part))
    case .and(let parts): .and(parts.map(criteria))
    case .or(let a, let b): .or(criteria(a), criteria(b))
    }
}

// MARK: - SMTP

private struct SwiftMailSubmission: SmtpSession {
    let server: SMTPServer

    func send(_ message: Data, from sender: String, to recipients: [String]) async throws {
        do {
            _ = try await server.sendRawMessage(message, from: EmailAddress(address: sender),
                                                to: recipients.map { EmailAddress(address: $0) })
        } catch let error as SMTPSendError {
            let reply = error.response
            switch error.acceptance {
            case .ambiguous: throw SmtpFailure.unknown
            case .rejectedPermanently, .notAccepted, .rejectedTransiently:
                guard let reply else { throw SmtpFailure.notSent }
                if error.retryDisposition == .permanent {
                    throw SmtpFailure.rejected(code: reply.code, message: reply.message, recipient: error.rejectedRecipient?.address)
                }
                throw SmtpFailure.later
            }
        } catch SMTPError.messageTooLarge(_, let limit) {
            throw SmtpFailure.tooLarge(limit: limit)
        } catch let error as SMTPError {
            // All of these come before the first command of the message
            switch error {
            case .sendFailed(let reason), .invalidEmailAddress(let reason):
                throw SmtpFailure.rejected(code: 0, message: reason, recipient: nil)
            default: throw SmtpFailure.notSent
            }
        } catch is CancellationError {
            // The library reports a cancellation in the middle of the dialogue as SMTPSendError
            throw CancellationError()
        } catch {
            throw SmtpFailure.unknown
        }
    }

    func close() async { try? await server.disconnect() }
}

// MARK: - Errors

private enum LibraryError {
    static func whileRunning(_ error: any Error, connected: Bool) -> any Error {
        if error is CancellationError { return error }
        if let failure = error as? ImapFailure { return failure }
        if let error = error as? IMAPError {
            switch error {
            case .timeout: return ImapFailure.timeout
            case .connectionFailed, .greetingFailed: return ImapFailure.connectionLost
            case .loginFailed(let text), .authFailed(let text): return refusedLogin(text)
            case _ where !connected: return ImapFailure.connectionLost
            case .selectFailed(let text):
                return isMissing(text) ? ImapFailure.folderMissing : isBusy(text) ? ImapFailure.busy : ImapFailure.refused(serverText(text))
            case .searchCharsetNotSupported: return ImapFailure.charsetUnsupported
            case .appendLimitExceeded: return ImapFailure.tooLarge
            default:
                let text = error.description
                return isBusy(text) ? ImapFailure.busy : ImapFailure.refused(serverText(text))
            }
        }
        if error is IMAPConnectionAbortedError || error is IMAPConnectionError { return ImapFailure.connectionLost }
        let type = String(reflecting: type(of: error))
        if type.hasPrefix("NIOCore.IOError") || type.hasPrefix("NIOCore.ChannelError") || type.contains("SSL") {
            return ImapFailure.connectionLost
        }
        return ImapFailure.malformed
    }

    static func whileOpening(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        if let failure = error as? ImapFailure { return failure }
        switch error {
        case let error as IMAPError:
            switch error {
            case .loginFailed(let text), .authFailed(let text): return refusedLogin(text)
            case .unsupportedAuthMechanism(let text): return ImapFailure.loginRefused(text)
            case .timeout: return ImapFailure.timeout
            case .greetingFailed(let text): return isBusy(text) ? ImapFailure.busy : ImapFailure.notMailServer
            default: return error.description.contains("TLS") ? ImapFailure.tls : ImapFailure.connectionLost
            }
        case let error as SMTPError:
            switch error {
            case .authenticationFailed(let text): return refusedLogin(text)
            case .tlsFailed(let text): return isUntrusted(text) ? ImapFailure.untrustedCertificate : ImapFailure.tls
            case .connectionFailed(let text) where text.contains("timeout"): return ImapFailure.timeout
            case .connectionFailed(let text) where text.contains("rejected"): return ImapFailure.busy
            case .connectionFailed: return ImapFailure.connectionLost
            default: return ImapFailure.notMailServer
            }
        case is IMAPConnectionAbortedError, is IMAPConnectionError: return ImapFailure.connectionLost
        default: break
        }
        // The errors of SwiftNIO; the module does not depend on it, so they are told apart by name
        let type = String(reflecting: type(of: error)), text = String(describing: error)
        if type.contains("SSL") { return isUntrusted(text) ? ImapFailure.untrustedCertificate : ImapFailure.tls }
        if type.hasSuffix("NIOConnectionError") {
            let attempts = Mirror(reflecting: error).children.first { $0.label == "connectionErrors" }?.value as? [Any]
            return attempts?.isEmpty == true ? ImapFailure.hostNotFound : ImapFailure.unreachable
        }
        if type.hasPrefix("NIOCore.ChannelError") { return text.lowercased().contains("timeout") ? ImapFailure.unreachable : ImapFailure.connectionLost }
        if type.hasPrefix("NIOCore.IOError") { return text.contains("reset") || text.contains("pipe") ? ImapFailure.connectionLost : ImapFailure.unreachable }
        return ImapFailure.notMailServer
    }

    private static func refusedLogin(_ text: String) -> ImapFailure {
        isBusy(text) ? .busy : .loginRefused(serverText(text))
    }

    private static func isUntrusted(_ text: String) -> Bool { text.uppercased().contains("CERTIFICATE") }

    /// Response codes of RFC 5530 and the wording of servers that do not use them.
    private static func isBusy(_ text: String) -> Bool {
        let text = text.lowercased()
        return ["[unavailable]", "[limit]", "[inuse]", "throttl", "too many", "temporar", "try again later", "overquota limit", "rate limit"]
            .contains { text.contains($0) }
    }

    private static func isMissing(_ text: String) -> Bool {
        let text = text.lowercased()
        return ["nonexistent", "not exist", "doesn't exist", "no such", "not found", "unknown mailbox", "unknown folder"]
            .contains { text.contains($0) }
    }

    /// The server's own words without the library's wrapping.
    private static func serverText(_ text: String) -> String {
        var text = text
        for prefix in ["Command failed: ", "Select mailbox failed: ", "Search failed: ", "Extended search failed: ", "Append failed: ", "Store failed: ", "Move failed: ", "Copy failed: ",
                       "Create mailbox failed: ", "Fetch failed: ", "PLAIN: ", "LOGIN: ", "NO ", "BAD "] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        return String(text.replacingOccurrences(of: "\r\n", with: " ").prefix(200))
    }
}
