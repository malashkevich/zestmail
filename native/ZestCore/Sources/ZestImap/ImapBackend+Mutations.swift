import Foundation
import ZestCore

// User actions. Every step first finds out which of the messages are still there, so a repeat after a lost answer
// does no harm.

extension ImapBackend {
    public func apply(_ mutation: Mutation) async throws {
        switch mutation {
        case .setRead(let ids, let isOn): try await setFlag(.seen, isOn, ids)
        case .setFlagged(let ids, let isOn): try await setFlag(.flagged, isOn, ids)
        case .archive(let ids): try await move(ids) { try await self.readyFolder(.archive, $0) }
        case .trash(let ids): try await move(ids) { try await self.readyFolder(.trash, $0) }
        case .move(let ids, let target):
            try await move(ids) { work in
                guard let folder = try await self.folder(target.rawValue, work) else { throw BackendError.notFound }
                return try await self.ready(folder, work)
            }
        case .addToMailbox, .removeFromMailbox, .relabel:
            throw BackendError.server(status: 400, message: "IMAP folders don’t support labels")
        case .deletePermanently(let ids):
            try await forEachFolder(of: ids, includingMarked: true) { _, uids, work in try await self.remove(uids, work) }
        }
    }

    private func setFlag(_ flag: ImapFlag, _ isOn: Bool, _ ids: [RemoteMessageID]) async throws {
        try await forEachFolder(of: ids) { _, uids, work in
            try await work.session.setFlags([flag], on: uids, add: isOn)
        }
    }

    /// Selects each folder and passes on the messages that are still in it.
    /// - Parameter includingMarked: also those marked deleted, to finish an interrupted deletion.
    func forEachFolder(of ids: [RemoteMessageID], includingMarked: Bool = false,
                               _ body: @escaping @Sendable (FolderKey, IndexSet, ImapWork) async throws -> Void) async throws {
        let groups = Self.grouped(ids)
        guard !groups.isEmpty else { return }
        try await reportingErrors {
            try await self.connections.foreground.run { work in
                for (key, uids) in groups {
                    guard let folder = try await self.folder(key.folder, work), !folder.isMissing else { continue }
                    let selection: ImapSelection
                    do { selection = try await work.open(key.folder) } catch ImapFailure.folderMissing { continue }
                    guard selection.uidValidity == key.validity else { continue }
                    var present = try await work.session.search(.undeleted, in: uids).intersection(uids)
                    // A move by copying could have been interrupted after the original was marked
                    let ours = includingMarked ? uids : await self.state.copied(uids, key)
                    let unfinished = ours.subtracting(present)
                    if !unfinished.isEmpty {
                        present.formUnion(try await work.session.search(.deleted, in: unfinished).intersection(unfinished))
                    }
                    if !present.isEmpty { try await body(key, present, work) }
                }
            }
        }
    }

    private func move(_ ids: [RemoteMessageID], to target: @escaping @Sendable (ImapWork) async throws -> ImapFolder) async throws {
        try await forEachFolder(of: ids) { key, uids, work in
            let target = try await target(work)
            guard target.path != key.folder else { return }
            // Creating the target could have changed what is selected
            _ = try await work.open(key.folder)
            if work.session.features.move {
                try await self.moveWithCommand(uids, key, to: target.path, work)
            } else {
                try await self.moveByCopying(uids, key, to: target.path, work)
            }
        }
    }

    private func moveWithCommand(_ uids: IndexSet, _ key: FolderKey, to target: String, _ work: ImapWork) async throws {
        let copied = try await work.session.move(uids, to: target)
        // iCloud sometimes leaves the original behind. It is deleted only if the server named its copy
        let left = try await work.session.search(.undeleted, in: uids).intersection(uids)
        guard !left.isEmpty else { return }
        let confirmed = left.intersection(IndexSet((copied?.uids ?? [:]).keys))
        ImapLog.failure("move: \(left.count) messages stayed in the source folder, copies confirmed: \(confirmed.count)")
        if !confirmed.isEmpty { try await remove(confirmed, work) }
    }

    private func moveByCopying(_ uids: IndexSet, _ key: FolderKey, to target: String, _ work: ImapWork) async throws {
        let done = await state.copied(uids, key, to: target)
        let rest = uids.subtracting(done)
        if !rest.isEmpty {
            _ = try await work.session.copy(rest, to: target)
            await state.setCopied(rest, key, to: target)
        }
        try await remove(uids, work)
        await state.setCopied(uids, key, to: nil)
    }

    /// Deletes messages of the selected folder for good.
    func remove(_ uids: IndexSet, _ work: ImapWork) async throws {
        try await work.session.setFlags([.deleted], on: uids, add: true)
        if work.session.features.uidPlus {
            try await work.session.expunge(uids)
        } else if try await work.session.search(.deleted) == uids {
            // Plain EXPUNGE deletes everything marked, including what another client marked and may still restore.
            // If there is something like that, ours stay marked: the app does not show marked messages
            try await work.session.expungeAll()
        }
    }
}
