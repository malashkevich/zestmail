import Foundation
import ZestCore
import ZestMime

extension ImapBackend {
    // MARK: - Sending

    public func send(_ rfc822: Data, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        let envelope = try Envelope(rfc822)
        let submission: any SmtpSession
        do {
            submission = try await reportingErrors { try await self.connections.opener.submission() }
        } catch {
            throw Self.openingError(error)
        }
        do {
            try await submission.send(OutgoingBytes.withoutBcc(rfc822), from: credentials.email, to: envelope.recipients)
        } catch {
            await submission.close()
            // The transport reports a cancellation after the message has left as .unknown
            throw error is CancellationError ? BackendError.offline : Self.sendError(error)
        }
        // Accepted. From here on nothing may look like a failed sending: the engine would send the message again
        ImapLog.event("send: accepted, recipients: \(envelope.recipients.count)")
        Task { await submission.close() }
        return await keepSentCopy(rfc822, id: envelope.messageID)
    }

    /// Nothing was transmitted yet, and the engine must know that: it treats 5xx and a cancellation as "unknown".
    private static func openingError(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError: BackendError.offline
        case BackendError.server(let status, let message) where status == 0 || status >= 500: NotSentError(message: message)
        default: error
        }
    }

    private static func sendError(_ error: any Error) -> any Error {
        guard let failure = error as? SmtpFailure else { return error }
        switch failure {
        case .notSent: return BackendError.offline
        case .later: return BackendError.rateLimited(retryAfter: 60)
        case .unknown: return BackendError.server(status: 0, message: "The connection dropped while the message was being sent.")
        case .tooLarge(let limit):
            let limit = limit.map { " The limit is \($0 / 1_000_000) MB." } ?? ""
            return BackendError.server(status: 413, message: "The message is too large for this mail server.\(limit)")
        case .rejected(_, let message, let recipient):
            let who = recipient.map { "The mail server refused the address \($0)" } ?? "The mail server refused the message"
            let reason = message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
            return BackendError.server(status: 422, message: reason.isEmpty ? who + "." : "\(who): \(reason)")
        }
    }

    /// Never throws: a copy that could not be saved is kept and saved later. The engine keeps one on disk too and
    /// calls `saveSentCopy`.
    private func keepSentCopy(_ message: Data, id: String) async -> RemoteMessageID {
        // The engine does not look for this message on the server; it only needs to know that it was sent
        let placeholder = RemoteMessageID("sent:\(id)")
        if capabilities.keepsSentCopy {
            for delay in timing.sentCopyDelays {
                try? await Task.sleep(for: delay)
                if let found = try? await findSent(rfcMessageID: id) { return found }
            }
            return placeholder
        }
        await state.addWaitingCopy(message, id: id)
        do {
            return try await saveWaitingCopy(message, id: id)
        } catch {
            ImapLog.failure("send: the copy is not in Sent yet, \(ImapLog.name(error))")
            return placeholder
        }
    }

    public func saveSentCopy(_ rfc822: Data) async throws {
        guard !capabilities.keepsSentCopy else { return }
        let id = OutgoingBytes.messageID(rfc822) ?? ""
        if await state.savedCopies.contains(id) { return }
        _ = try await reportingErrors { try await self.saveWaitingCopy(rfc822, id: id) }
    }

    private func saveWaitingCopy(_ message: Data, id: String) async throws -> RemoteMessageID {
        // An interrupted task must not lose the copy, hence a task of its own
        let saved: RemoteMessageID? = try await Task {
            try await self.connections.foreground.run { work -> RemoteMessageID? in
                let sent = try await self.readyFolder(.sent, work)
                // A previous attempt could have reached the server
                if let found = try await self.find(id, in: sent.path, work) { return found }
                return try await self.append(message, to: sent.path, flags: [.seen], id: id, work)
            }
        }.value
        await state.copySaved(id)
        return saved ?? RemoteMessageID("sent:\(id)")
    }

    /// What was left over when the connection failed: copies for Sent and replaced drafts. Lives only while the app
    /// runs.
    func finishDelayedWork() async {
        for (id, message) in await state.waitingCopies {
            do { _ = try await saveWaitingCopy(message, id: id) } catch { return }
            ImapLog.event("a delayed copy was saved to Sent")
        }
        for id in await state.obsoleteDrafts {
            do { try await deleteDraft(id) } catch { return }
            await state.removeObsoleteDraft(id)
        }
    }

    public func findSent(rfcMessageID: String) async throws -> RemoteMessageID? {
        if await state.waitingCopies[rfcMessageID] != nil { return RemoteMessageID("sent:\(rfcMessageID)") }
        return try await reportingErrors {
            try await self.connections.foreground.run { work in
                let folders = try await self.folders(work).filter { !$0.isMissing }
                // Then "All Mail": the server may hide Sent or file its own copy elsewhere. In Gmail it is the archive
                let isGmail = self.credentials.settings.isGmail
                let places = [folders.first { $0.role == .sent }, folders.first { $0.role == .all || (isGmail && $0.role == .archive) }]
                for folder in places.compactMap({ $0 }) {
                    if let found = try await self.find(rfcMessageID, in: folder.path, work) { return found }
                }
                return nil
            }
        }
    }

    /// The newest message with this Message-ID, in the original header or in our copy of it.
    private func find(_ id: String, in folder: String, _ work: ImapWork) async throws -> RemoteMessageID? {
        let selection = try await work.reopen(folder)
        guard selection.messages > 0, !id.isEmpty else { return nil }
        for name in [OutgoingHeader.id, "Message-ID"] {
            do {
                if let uid = try await work.session.search(.and([.undeleted, .header(name, id)])).last {
                    return ImapMessageKey(folder: folder, validity: selection.uidValidity, uid: uid).id
                }
            } catch let failure as ImapFailure where !failure.breaksSession {
                // Not every server can search by an arbitrary header
            }
        }
        // Nor does every server admit it: look at the latest ones ourselves
        let latest = try await work.session.search(.undeleted).highest(20)
        guard !latest.isEmpty else { return nil }
        let match = try await work.session.messages(latest, headersOnly: true)
            .filter { $0.messageID.map(ImapMapping.messageIDs)?.first == id }.map(\.uid).max()
        return match.map { ImapMessageKey(folder: folder, validity: selection.uidValidity, uid: $0).id }
    }

    /// nil if the message was written but the server did not say where and it could not be found.
    private func append(_ message: Data, to folder: String, flags: Set<ImapFlag>, id: String, _ work: ImapWork) async throws -> RemoteMessageID? {
        if let place = try await work.session.append(OutgoingBytes.withNetworkLineEndings(message), to: folder, flags: flags) {
            return ImapMessageKey(folder: folder, validity: place.uidValidity, uid: place.uid).id
        }
        return try? await find(id, in: folder, work)
    }

    // MARK: - Drafts

    public func saveDraft(_ rfc822: Data, replacing: RemoteMessageID?, replyingTo thread: RemoteThreadID?) async throws -> RemoteMessageID {
        let id = OutgoingBytes.messageID(rfc822) ?? ""
        let saved = try await reportingErrors {
            // Not repeated automatically: if the answer was lost, the draft may be there already, and a second one
            // would stay forever
            try await self.connections.foreground.run(repeating: false) { work in
                let drafts = try await self.readyFolder(.drafts, work)
                guard let saved = try await self.append(rfc822, to: drafts.path, flags: [.draft, .seen], id: id, work) else {
                    throw ImapFailure.refused("The server did not say where it saved the draft.")
                }
                return saved
            }
        }
        if let replacing, replacing != saved {
            // The new version is saved, so a failure here is not a failure of the whole
            do { try await deleteDraft(replacing) } catch { await state.addObsoleteDraft(replacing) }
        }
        return saved
    }

    public func deleteDraft(_ id: RemoteMessageID) async throws {
        try await forEachFolder(of: [id], includingMarked: true) { _, uids, work in try await self.remove(uids, work) }
    }
}

/// Who sends the message and to whom.
struct Envelope: Equatable {
    var recipients: [String]
    var messageID: String

    init(_ rfc822: Data) throws {
        let headers = OutgoingBytes.headers(rfc822)
        guard let parsed = try? MimeParser.parse(headers + Data("\r\n".utf8)) else {
            throw BackendError.server(status: 400, message: "The message can’t be read.")
        }
        var seen: Set<String> = []
        recipients = (parsed.to + parsed.cc + parsed.bcc).map(\.email).filter { seen.insert($0.lowercased()).inserted }
        guard !recipients.isEmpty else { throw BackendError.server(status: 400, message: "The message has no recipients.") }
        // Addresses go into protocol commands
        if let wrong = recipients.first(where: { !EmailAddress(email: $0).isValid }) {
            throw BackendError.server(status: 422, message: "\(wrong) is not a valid address.")
        }
        messageID = OutgoingBytes.messageID(rfc822) ?? ""
    }
}

/// Work with the bytes of a finished message, without parsing it.
enum OutgoingBytes {
    /// The header with the line ending of its last line.
    static func headers(_ message: Data) -> Data {
        let end = message.firstRange(of: Data("\r\n\r\n".utf8)).map { $0.lowerBound + 2 }
            ?? message.firstRange(of: Data("\n\n".utf8)).map { $0.lowerBound + 1 } ?? message.endIndex
        return Data(message[message.startIndex..<end])
    }

    /// Bcc is for the server only: the recipients must not see it.
    static func withoutBcc(_ message: Data) -> Data {
        let headers = headers(message)
        var kept = Data(), isDropping = false
        var lineStart = headers.startIndex
        while lineStart < headers.endIndex {
            let lineEnd = headers[lineStart...].firstIndex(of: 0x0A).map { $0 + 1 } ?? headers.endIndex
            let line = headers[lineStart..<lineEnd]
            // A line that starts with a space continues the previous one
            if line.first != 0x20, line.first != 0x09 {
                let name = String(decoding: line.prefix { $0 != 0x3A }, as: UTF8.self).trimmingCharacters(in: .whitespaces).lowercased()
                isDropping = name == "bcc" || name == "resent-bcc"
            }
            if !isDropping { kept.append(line) }
            lineStart = lineEnd
        }
        return withNetworkLineEndings(kept + message.dropFirst(headers.count))
    }

    /// Both protocols require CRLF.
    static func withNetworkLineEndings(_ message: Data) -> Data {
        var result = Data(capacity: message.count)
        var previous: UInt8 = 0
        for byte in message {
            if byte == 0x0A, previous != 0x0D { result.append(0x0D) }
            result.append(byte)
            previous = byte
        }
        return result
    }

    /// Our own copy of Message-ID comes first: it is what the engine searches by.
    static func messageID(_ message: Data) -> String? {
        // "\r\n" is a single Character, hence the comparison by scalars
        let text = String(decoding: headers(message), as: UTF8.self)
            .replacing(/\r?\n[ \t]+/.matchingSemantics(.unicodeScalar), with: " ")
        for name in [OutgoingHeader.id, "Message-ID"] {
            for line in text.split(whereSeparator: \.isNewline) where line.lowercased().hasPrefix(name.lowercased() + ":") {
                if let id = ImapMapping.messageIDs(String(line.dropFirst(name.count + 1))).first { return id }
            }
        }
        return nil
    }
}
