import AppKit
import Observation
import ZestCore
import ZestMime
import ZestStore

/// The addresses of one mailbox and its signatures, the name and the photo of its owner, for the messages being written and the settings.
@Observable @MainActor
final class SendersModel {
    private(set) var settings: SenderSettings
    /// nil: the owner has none, or it could not be loaded yet.
    private(set) var photo: NSImage?

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let account: AccountID
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var photoURL: URL?
    @ObservationIgnored private var photoTask: Task<Void, Never>?
    /// Writes go one after another: a later text of a signature never ends up under an earlier one.
    @ObservationIgnored private var lastWrite: Task<Void, Never>?
    @ObservationIgnored var onProblem: (String) -> Void = { _ in }

    init(store: Store, account: AccountID) {
        self.store = store
        self.account = account
        settings = (try? store.senders(of: account).fetchNow()) ?? SenderSettings()
    }

    /// - Parameter earlier: the only signature earlier versions had, in plain text. It becomes an ordinary one.
    /// - Parameter adopted: it is in the database now.
    func start(earlier: String?, adopted: @escaping () -> Void) {
        guard task == nil else { return }
        let store = self.store, account = self.account
        task = Task { [weak self] in
            do {
                if let earlier {
                    if let html = MessageSignature.html(earlier) { try await store.adoptSignature(html: html, account: account) }
                    adopted()
                }
                for try await settings in store.senders(of: account).values {
                    guard let self, !Task.isCancelled else { return }
                    self.settings = settings
                    self.showPhoto(at: settings.profile.photoURL)
                }
            } catch {}
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        photoTask?.cancel()
        photoURL = nil
    }

    // MARK: - The owner

    /// - Parameter name: empty, or the same as on the server: the name follows the server.
    func setAccountName(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines), account = account
        let own = name == settings.serverName ? nil : name
        write { try await $0.setAccountName(own, of: account) }
    }

    /// The old photo stays until the new one is loaded.
    private func showPhoto(at url: URL?) {
        guard url != photoURL else { return }
        photoURL = url
        photoTask?.cancel()
        guard let url else { return photo = nil }
        photoTask = Task { [weak self] in
            while !Task.isCancelled {
                let image = await Pictures.photo(at: url)
                guard !Task.isCancelled else { return }
                if let image {
                    self?.photo = NSImage(cgImage: image, size: .zero)
                    return
                }
                // No network, most likely.
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    // MARK: - Addresses

    /// Adds an address, or changes the name of one that is already there.
    func addIdentity(name: String, email: String) {
        let account = account
        write { try await $0.addIdentity(name: name, email: email, account: account) }
    }

    func rename(_ identity: SenderIdentity, to name: String) { write { try await $0.renameIdentity(identity.id, to: name) } }
    func remove(_ identity: SenderIdentity) { write { try await $0.removeIdentity(identity.id) } }
    func makeDefault(_ identity: SenderIdentity) { write { try await $0.setDefaultIdentity(identity.id) } }
    func setSignature(_ choice: SenderIdentity.SignatureChoice, of identity: SenderIdentity) {
        write { try await $0.setSignature(choice, of: identity.id) }
    }

    // MARK: - Signatures

    /// - Returns: the new signature. The first one is used at once.
    func addSignature() async -> SignatureID? {
        let names = Set(settings.signatures.map(\.name)), isFirst = names.isEmpty
        let name = names.contains("Signature") ? (2...).lazy.map { "Signature \($0)" }.first { !names.contains($0) } ?? "Signature" : "Signature"
        do {
            let id = try await store.addSignature(name: name, html: "", account: account, isDefault: true)
            if isFirst, let identity = settings.defaultIdentity { try await store.setSignature(.chosen(id), of: identity.id) }
            return id
        } catch {
            onProblem(ErrorText.describe(error))
            return nil
        }
    }

    func update(_ id: SignatureID, name: String, html: String) { write { try await $0.updateSignature(id, name: name, html: html) } }
    func restore(_ id: SignatureID) { write { try await $0.restoreSignature(id) } }
    func removeSignature(_ id: SignatureID) { write { try await $0.removeSignature(id) } }

    /// Everything the settings have asked for is in the database.
    func finishWriting() async { await lastWrite?.value }

    private func write(_ change: @escaping @Sendable (Store) async throws -> Void) {
        let previous = lastWrite, store = self.store
        lastWrite = Task {
            await previous?.value
            do { try await change(store) } catch { onProblem(ErrorText.describe(error)) }
        }
    }
}
