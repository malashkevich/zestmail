import Observation
import ZestCore
import ZestMime
import ZestStore

/// The addresses of one mailbox and its signatures, for the messages being written and the settings.
@Observable @MainActor
final class SendersModel {
    private(set) var settings: SenderSettings

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let account: AccountID
    @ObservationIgnored private var task: Task<Void, Never>?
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
                }
            } catch {}
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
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
