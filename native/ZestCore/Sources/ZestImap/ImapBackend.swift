import Foundation
import ZestCore

/// An ordinary mailbox: IMAP for reading, SMTP for sending. Folders, synchronization per folder.
///
/// The files are split by task: +Changes, +Mutations, +Sending, +Search, +Events.
public final class ImapBackend: MailBackend {
    /// The largest message the app downloads.
    static let maxMessageBytes = 64 << 20

    public let capabilities: BackendCapabilities
    let credentials: ImapCredentials
    let connections: ImapConnections
    let timing: ImapTiming
    let state = ImapState()
    let searches = SearchResults()

    init(credentials: ImapCredentials, transport: any ImapTransport, timing: ImapTiming = ImapTiming()) {
        self.credentials = credentials
        self.timing = timing
        connections = ImapConnections(credentials: credentials, transport: transport, timing: timing)
        capabilities = BackendCapabilities(containerKind: .folders, serverThreads: false, syncScope: .mailbox,
                                           keepsSentCopy: credentials.settings.isGmail, customLabels: false,
                                           // Even Gmail can hide its Sent folder from IMAP
                                           confirmsUnsent: false, deletesPermanently: true, managesMailboxes: true,
                                           // There folders are labels: without one the message is still in "All Mail"
                                           keepsMailOfDeletedMailbox: credentials.settings.isGmail, listHeaderBatch: 200,
                                           // A connection does one thing at a time, and there is one for all background work
                                           prefetchConcurrency: 1)
    }

    // MARK: - Folders

    public func listMailboxes() async throws -> [RemoteMailbox] {
        try await reportingErrors {
            await self.finishDelayedWork()
            return try await self.connections.background.run { work in
                let folders = try await self.loadFolders(work)
                let known = Set(folders.map(\.path))
                var mailboxes: [RemoteMailbox] = []
                for folder in folders {
                    var mailbox = RemoteMailbox(id: folder.id, name: folder.name, kind: .folders, role: folder.role,
                                                parentID: folder.parent.flatMap { known.contains($0) ? RemoteMailboxID($0) : nil })
                    if folder.isMissing {
                        mailbox.unreadCount = 0; mailbox.totalCount = 0
                    } else {
                        do {
                            let status = try await work.session.status(folder.path)
                            mailbox.unreadCount = status.unseen; mailbox.totalCount = status.messages
                        } catch let failure as ImapFailure where !failure.breaksSession {
                            // A folder without access or deleted a moment ago: the others still have counts
                        }
                    }
                    mailboxes.append(mailbox)
                }
                return mailboxes
            }
        }
    }

    @discardableResult
    func loadFolders(_ work: ImapWork) async throws -> [ImapFolder] {
        let folders = ImapFolders.assign(try await work.session.folders(), prefix: work.session.personalPrefix,
                                         isGmail: credentials.settings.isGmail)
        await state.setFolders(folders)
        return folders
    }

    func folders(_ work: ImapWork) async throws -> [ImapFolder] {
        if let folders = await state.folders { return folders }
        return try await loadFolders(work)
    }

    /// nil means there is no such folder.
    func folder(_ path: String, _ work: ImapWork) async throws -> ImapFolder? {
        try await folders(work).first { $0.path == path }
    }

    /// The folder with the role, created on the server if it was missing.
    func readyFolder(_ role: MailboxRole, _ work: ImapWork) async throws -> ImapFolder {
        guard let folder = try await folders(work).first(where: { $0.role == role }) else { throw ImapFailure.folderMissing }
        return try await ready(folder, work)
    }

    func ready(_ folder: ImapFolder, _ work: ImapWork) async throws -> ImapFolder {
        guard folder.isMissing else { return folder }
        do {
            try await work.session.createFolder(folder.path)
        } catch let failure as ImapFailure where !failure.breaksSession {
            // It may have appeared since the listing; if not, the list below will show that
        }
        guard let created = try await loadFolders(work).first(where: { $0.path == folder.path }), !created.isMissing else {
            throw ImapFailure.refused("The server did not create the folder \(folder.name).")
        }
        return created
    }

    // MARK: - Pages

    public func page(of mailbox: RemoteMailboxID, before token: PageToken?, limit: Int) async throws -> HeaderPage {
        let position = token.flatMap(FolderPosition.init)
        if token != nil, position == nil { throw BackendError.server(status: 400, message: "Invalid page token") }
        return try await reportingErrors {
            try await self.connections.foreground.run { work in
                guard let folder = try await self.folder(mailbox.rawValue, work) else { throw BackendError.notFound }
                if folder.isMissing { return HeaderPage(headers: []) }
                let index = try await self.index(of: folder.path, work)
                if let position, position.validity != index.validity {
                    throw BackendError.server(status: 400, message: "The folder was rebuilt on the server")
                }
                let entries = index.entries(after: position?.entry, limit: max(1, limit))
                let headers = try await self.headers(IndexSet(entries.map(\.uid)), in: folder.path, validity: index.validity, work)
                let last = entries.last.flatMap { $0 == index.entries.last ? nil : $0 }
                return HeaderPage(headers: entries.compactMap { headers[$0.uid] },
                                  nextToken: last.map { FolderPosition(validity: index.validity, entry: $0).token })
            }
        }
    }

    /// The folder's order, brought up to date. The first time it reads the dates of all messages.
    private func index(of path: String, _ work: ImapWork) async throws -> FolderIndex {
        let selection = try await work.reopen(path)
        var index = await state.index(path) ?? FolderIndex(validity: selection.uidValidity)
        if index.validity != selection.uidValidity { index = FolderIndex(validity: selection.uidValidity) }
        let present = selection.messages == 0 ? IndexSet() : try await work.session.search(.undeleted)
        let added = present.subtracting(index.uids)
        if added.isEmpty, present == index.uids { return index }
        index.update(present: present, added: added.isEmpty ? [] : try await work.session.arrivals(of: added))
        await state.setIndex(index, path)
        return index
    }

    // MARK: - Headers and messages

    /// The folder must be selected. Messages that are gone are missing from the answer.
    func headers(_ uids: IndexSet, in folder: String, validity: UInt32, _ work: ImapWork) async throws -> [Int: RemoteHeader] {
        guard !uids.isEmpty else { return [:] }
        var headers: [Int: RemoteHeader] = [:]
        // Only flags change in a message that has been read once
        let cached = await state.headers(uids, folder: folder, validity: validity)
        if !cached.isEmpty {
            let flags = try await work.session.flags(of: IndexSet(cached.keys))
            for (uid, flags) in flags where !flags.contains(.deleted) {
                guard var header = cached[uid] else { continue }
                ImapMapping.apply(flags, to: &header)
                headers[uid] = header
            }
        }
        let wanted = uids.subtracting(IndexSet(cached.keys))
        guard !wanted.isEmpty else { return headers }

        let headersOnly = await state.needsPlainHeaders(wanted, folder: folder, validity: validity)
        let messages: [ImapMessage]
        do {
            messages = try await work.session.messages(wanted, headersOnly: headersOnly).filter { !$0.flags.contains(.deleted) }
        } catch ImapFailure.malformed where !headersOnly {
            // One of them has a structure the library cannot read. The connection is closed; on the new one these
            // messages are read without the structure
            await state.usePlainHeaders(wanted, folder: folder, validity: validity)
            ImapLog.failure("headers: unreadable structure among \(wanted.count) messages, reading plain headers")
            throw ImapFailure.connectionLost
        }
        var parts: [Int: ImapMessage.Part] = [:]
        for message in messages { parts[message.uid] = ImapMapping.previewPart(message) }
        let beginnings = parts.isEmpty ? [:] : try await work.session.beginnings(
            of: messages.compactMap { message in
                parts[message.uid].map { ImapPartRequest(uid: message.uid, section: $0.section, size: $0.size) }
            }, limit: ImapMapping.previewBytes)
        for message in messages {
            var preview = ""
            if let part = parts[message.uid], let beginning = beginnings[message.uid] {
                preview = ImapMapping.preview(beginning, of: part)
            }
            headers[message.uid] = ImapMapping.header(message, folder: folder, validity: validity, preview: preview)
        }
        await state.remember(headers, folder: folder, validity: validity)
        return headers
    }

    public func fetchRaw(_ id: RemoteMessageID) async throws -> Data { try await raw(id, connections.foreground) }

    /// On the connection of the synchronization, so that an opened message does not wait for the ones downloaded in advance.
    public func fetchRaw(_ id: RemoteMessageID, urgency: FetchUrgency) async throws -> Data { try await raw(id, connections.background) }

    private func raw(_ id: RemoteMessageID, _ lane: ImapLane) async throws -> Data {
        guard let key = ImapMessageKey(id) else { throw BackendError.notFound }
        return try await reportingErrors {
            try await lane.run { work in
                guard try await self.open(key, work) else { throw BackendError.notFound }
                guard let size = try await work.session.size(of: key.uid) else { throw BackendError.notFound }
                guard size <= Self.maxMessageBytes else {
                    throw BackendError.server(status: 413, message: "This message is too large to download.")
                }
                // The time covers the whole answer: count on at least 50 KB/s
                return try await work.session.raw(key.uid, timeout: max(60, size / 50_000))
            }
        }
    }

    /// Selects the message's folder. false: the folder is gone or was rebuilt, so the id means nothing.
    private func open(_ key: ImapMessageKey, _ work: ImapWork) async throws -> Bool {
        guard let folder = try await folder(key.folder, work), !folder.isMissing else { return false }
        return try await work.open(key.folder).uidValidity == key.validity
    }

    public func fetchHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteHeader] {
        let groups = Self.grouped(ids)
        guard !groups.isEmpty else { return [] }
        return try await reportingErrors {
            try await self.connections.foreground.run { work in
                var found: [RemoteMessageID: RemoteHeader] = [:]
                for (key, uids) in groups {
                    do {
                        guard try await self.open(ImapMessageKey(folder: key.folder, validity: key.validity, uid: 1), work) else { continue }
                    } catch ImapFailure.folderMissing { continue }
                    for header in try await self.headers(uids, in: key.folder, validity: key.validity, work).values { found[header.id] = header }
                }
                return ids.compactMap { found[$0] }
            }
        }
    }

    public func fetchListHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteMessageID: ListHeaders] {
        let groups = Self.grouped(ids)
        guard !groups.isEmpty else { return [:] }
        return try await reportingErrors {
            try await self.connections.foreground.run { work in
                var found: [RemoteMessageID: ListHeaders] = [:]
                for (key, uids) in groups {
                    do {
                        guard try await self.open(ImapMessageKey(folder: key.folder, validity: key.validity, uid: 1), work) else { continue }
                    } catch ImapFailure.folderMissing { continue }
                    for (uid, list) in try await work.session.listHeaders(of: uids) {
                        found[ImapMessageKey(folder: key.folder, validity: key.validity, uid: uid).id] = list
                    }
                }
                return found
            }
        }
    }

    struct FolderKey: Hashable, Sendable { var folder: String; var validity: UInt32 }

    /// Ids that are not ours are dropped: such messages cannot exist.
    static func grouped(_ ids: [RemoteMessageID]) -> [(key: FolderKey, uids: IndexSet)] {
        var groups: [FolderKey: IndexSet] = [:]
        for key in ids.compactMap(ImapMessageKey.init) {
            groups[FolderKey(folder: key.folder, validity: key.validity), default: IndexSet()].insert(key.uid)
        }
        return groups.map { ($0.key, $0.value) }.sorted { $0.key.folder < $1.key.folder }
    }

    // MARK: - Errors

    func reportingErrors<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let failure as ImapFailure {
            throw failure.backendError
        }
    }
}

extension ImapFailure {
    /// How the engine should see it. 4xx means there is no point in repeating.
    var backendError: BackendError {
        switch self {
        case .connectionLost, .timeout, .hostNotFound, .unreachable: .offline
        case .loginRefused: .authenticationRequired
        case .busy: .rateLimited(retryAfter: 60)
        case .folderMissing: .notFound
        case .tooLarge: .server(status: 413, message: "The message is too large for this mail server.")
        case .charsetUnsupported: .server(status: 422, message: "This mail server can’t search for these characters.")
        case .tls: .server(status: 503, message: "Couldn’t open a secure connection to the mail server.")
        case .untrustedCertificate: .server(status: 503, message: "The mail server’s certificate is not trusted.")
        case .notMailServer, .malformed: .server(status: 502, message: "The mail server sent an answer the app can’t read.")
        case .refused(let text): .server(status: 500, message: text.isEmpty ? "The mail server refused the request." : text)
        }
    }
}

/// What the backend remembers between requests. Everything here can be read from the server again.
actor ImapState {
    private(set) var folders: [ImapFolder]?
    private var indexes: [String: FolderIndex] = [:]
    private var headers: [RemoteMessageID: RemoteHeader] = [:]
    private var plainHeaders: Set<RemoteMessageID> = []
    private static let maxHeaders = 5000

    func setFolders(_ folders: [ImapFolder]) { self.folders = folders }
    func index(_ path: String) -> FolderIndex? { indexes[path] }
    func setIndex(_ index: FolderIndex, _ path: String) { indexes[path] = index }
    /// These folders are gone, or others have their names now.
    func forget(_ paths: [String]) {
        folders = nil
        for path in paths { indexes[path] = nil }
    }

    func headers(_ uids: IndexSet, folder: String, validity: UInt32) -> [Int: RemoteHeader] {
        var found: [Int: RemoteHeader] = [:]
        for uid in uids { found[uid] = headers[ImapMessageKey(folder: folder, validity: validity, uid: uid).id] }
        return found
    }

    func remember(_ new: [Int: RemoteHeader], folder: String, validity: UInt32) {
        if headers.count + new.count > Self.maxHeaders { headers = [:] }
        for header in new.values { headers[header.id] = header }
    }

    func needsPlainHeaders(_ uids: IndexSet, folder: String, validity: UInt32) -> Bool {
        !plainHeaders.isEmpty && uids.contains { plainHeaders.contains(ImapMessageKey(folder: folder, validity: validity, uid: $0).id) }
    }

    func usePlainHeaders(_ uids: IndexSet, folder: String, validity: UInt32) {
        for uid in uids { plainHeaders.insert(ImapMessageKey(folder: folder, validity: validity, uid: uid).id) }
    }

    // MARK: Sending

    /// Messages the SMTP server accepted whose copies are not in Sent yet, by Message-ID.
    private(set) var waitingCopies: [String: Data] = [:]
    func addWaitingCopy(_ message: Data, id: String) { waitingCopies[id] = message }
    /// Copies known to be in Sent: no need to ask the server again.
    private(set) var savedCopies: Set<String> = []
    func copySaved(_ id: String) {
        waitingCopies[id] = nil
        if !id.isEmpty { savedCopies.insert(id) }
    }

    /// Replaced drafts that could not be deleted right away.
    private(set) var obsoleteDrafts: Set<RemoteMessageID> = []
    func addObsoleteDraft(_ id: RemoteMessageID) { obsoleteDrafts.insert(id) }
    func removeObsoleteDraft(_ id: RemoteMessageID) { obsoleteDrafts.remove(id) }

    // MARK: Moves without the MOVE command

    /// Messages copied to `target` but not yet deleted at the source: a repeat must not copy them again.
    private var copied: [RemoteMessageID: String] = [:]
    func copied(_ uids: IndexSet, _ key: ImapBackend.FolderKey, to target: String) -> IndexSet {
        uids.filteredIndexSet { copied[ImapMessageKey(folder: key.folder, validity: key.validity, uid: $0).id] == target }
    }
    func copied(_ uids: IndexSet, _ key: ImapBackend.FolderKey) -> IndexSet {
        copied.isEmpty ? IndexSet() : uids.filteredIndexSet {
            copied[ImapMessageKey(folder: key.folder, validity: key.validity, uid: $0).id] != nil
        }
    }
    func setCopied(_ uids: IndexSet, _ key: ImapBackend.FolderKey, to target: String?) {
        for uid in uids { copied[ImapMessageKey(folder: key.folder, validity: key.validity, uid: uid).id] = target }
    }
}
