import Foundation
import ZestCore

/// Folders made by the user: create, rename, delete. The id of a folder is its path, so renaming changes it.
extension ImapBackend {
    public func createMailbox(named name: String, in parent: RemoteMailboxID?) async throws -> RemoteMailboxID {
        try await editingFolders { work in
            let listed = try await work.session.folders()
            var prefix = work.session.personalPrefix, delimiter = listed.lazy.compactMap(\.delimiter).first
            if let parent {
                let info = try await self.userFolder(parent.rawValue, listed, work)
                guard let own = info.delimiter, !own.isEmpty else {
                    throw ImapFailure.refused("This mail server doesn’t have folders inside folders.")
                }
                delimiter = own
                prefix = info.path + own
            }
            let path = prefix + (try Self.wireName(name, delimiter: delimiter))
            try await work.session.createFolder(path)
            return RemoteMailboxID(path)
        }
    }

    @discardableResult
    public func renameMailbox(_ id: RemoteMailboxID, named name: String) async throws -> [RemoteMailboxID: RemoteMailboxID] {
        try await editingFolders { work in
            let listed = try await work.session.folders()
            let info = try await self.userFolder(id.rawValue, listed, work)
            var parts = [info.path]
            if let delimiter = info.delimiter, !delimiter.isEmpty { parts = info.path.components(separatedBy: delimiter) }
            parts[parts.count - 1] = try Self.wireName(name, delimiter: info.delimiter)
            let path = parts.joined(separator: info.delimiter ?? "")
            guard path != info.path else { return [:] }
            try await self.leave(work)
            try await work.session.renameFolder(info.path, to: path)
            var renamed: [RemoteMailboxID: RemoteMailboxID] = [:]
            for old in Self.subtree(of: info, listed).map(\.path) {
                let new = path + old.dropFirst(info.path.count)
                await self.state.forget([old, new])
                renamed[RemoteMailboxID(old)] = RemoteMailboxID(new)
            }
            return renamed
        }
    }

    /// Servers refuse to delete a folder with folders in it, or keep an empty shell of it, so the innermost go first.
    public func deleteMailbox(_ id: RemoteMailboxID) async throws {
        try await editingFolders { work in
            let listed = try await work.session.folders()
            guard listed.contains(where: { $0.path == id.rawValue }) else { return }
            let info = try await self.userFolder(id.rawValue, listed, work)
            let doomed = Self.subtree(of: info, listed).sorted { $0.path.count > $1.path.count }
            try await self.leave(work)
            for folder in doomed {
                do {
                    try await work.session.deleteFolder(folder.path)
                } catch let failure as ImapFailure where !failure.breaksSession {
                    // An outer folder that is not a mailbox may have gone together with the last one inside it
                    guard try await work.session.folders().contains(where: { $0.path == folder.path }) else { continue }
                    if folder.isSelectable { throw failure }
                }
            }
            await self.state.forget(doomed.map(\.path))
        }
    }

    private func editingFolders<T: Sendable>(_ body: @escaping @Sendable (ImapWork) async throws -> T) async throws -> T {
        try await reportingErrors {
            try await self.connections.foreground.run { work in
                let result = try await body(work)
                try await self.loadFolders(work)
                return result
            }
        }
    }

    /// Some servers refuse to touch a selected folder, others drop the connection.
    private func leave(_ work: ImapWork) async throws { _ = try await work.reopen("INBOX") }

    /// Folders with a role are not the user's to rename or delete: the app and the server count on them.
    private func userFolder(_ path: String, _ listed: [ImapFolderInfo], _ work: ImapWork) async throws -> ImapFolderInfo {
        guard let info = listed.first(where: { $0.path == path }) else { throw ImapFailure.folderMissing }
        let roles = ImapFolders.assign(listed, prefix: work.session.personalPrefix, isGmail: credentials.settings.isGmail)
        guard roles.first(where: { $0.path == path })?.role == nil else {
            throw BackendError.server(status: 400, message: "This folder belongs to the mail server and can’t be changed.")
        }
        return info
    }

    private static func subtree(of info: ImapFolderInfo, _ listed: [ImapFolderInfo]) -> [ImapFolderInfo] {
        guard let delimiter = info.delimiter, !delimiter.isEmpty else { return [info] }
        return [info] + listed.filter { $0.path.hasPrefix(info.path + delimiter) }
    }

    private static func wireName(_ name: String, delimiter: String?) throws -> String {
        if let delimiter, !delimiter.isEmpty, name.contains(delimiter) {
            throw BackendError.server(status: 400, message: "The name can’t contain “\(delimiter)”.")
        }
        // Wildcards of LIST
        if name.contains(where: { "*%".contains($0) }) {
            throw BackendError.server(status: 400, message: "The name can’t contain “*” or “%”.")
        }
        return ModifiedUTF7.encode(name)
    }
}
