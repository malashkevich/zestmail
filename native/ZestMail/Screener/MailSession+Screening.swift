import Foundation
import ZestCore
import ZestEngine
import ZestStore

/// Decisions about senders and conversations. All of them work without a network.
extension MailSession {
    // MARK: - Whom a decision is about

    /// nil for the user's own addresses and for what is not an address.
    func senderKey(_ address: EmailAddress?) -> SenderKey? {
        guard let address, address.isValid, !isOwn(address) else { return nil }
        return SenderKey(address: address.email)
    }

    /// nil where a decision about the whole domain makes no sense: anybody can have an address there, or it is the user's own.
    func domainKey(_ address: EmailAddress?) -> SenderKey? {
        guard let address = senderKey(address), let domain = SenderKey(domainOf: address.rawValue), canDecide(about: domain) else { return nil }
        return domain
    }

    func canDecide(about key: SenderKey) -> Bool {
        guard ([email] + messageList.inbox.aliases).allSatisfy({ !key.covers($0) }) else { return false }
        return !key.isDomain || !key.isPublicDomain
    }

    // MARK: - Blocking

    /// Blocks at once, or asks first if there is something to clean up.
    func askToBlock(_ senders: [SenderKey]) {
        let store = self.store, account = accountID
        Task {
            let count = (try? await store.inboxMessages(from: senders, account: account).fetch().count) ?? 0
            if count > 0 { screening.question = .cleanUp(senders, messages: count) } else { block(senders) }
        }
    }

    /// - Parameter cleaning: also move what is in Inbox from them.
    func block(_ senders: [SenderKey], cleaning: Bool = false) {
        guard !senders.isEmpty else { return }
        let store = self.store, account = accountID, names = Self.names(senders)
        Task {
            let moved = cleaning ? (try? await store.inboxMessages(from: senders, account: account).fetch()) ?? [] : []
            moveSelection(awayFrom: moved)
            run(undoTitle: "Block", done: moved.isEmpty ? "\(names) blocked"
                : "\(names) blocked, \(moved.count == 1 ? "1 message" : "\(moved.count) messages") moved to \(blockedPlaceTitle)") {
                try await $0.block(senders, cleaning: cleaning)
            }
        }
    }

    func unblock(_ senders: [SenderKey]) {
        run(undoTitle: "Unblock", done: "\(Self.names(senders)) unblocked") { try await $0.unblock(senders) }
    }

    /// Out of the Screener, now and later.
    func allowSenders(_ senders: [SenderKey]) {
        run(undoTitle: "Allow", done: "\(Self.names(senders)) allowed") { try await $0.allow(senders) }
    }

    func forgetDecision(about senders: [SenderKey]) {
        run(undoTitle: "Change", done: "\(Self.names(senders)) removed from the list") { try await $0.forgetDecision(about: senders) }
    }

    /// Where mail from blocked senders goes in this mailbox. A server may lack one of the two.
    var blockedPlaceTitle: String {
        let roles: [MailboxRole] = screening.policy.blockedPlace == .trash ? [.trash, .junk] : [.junk, .trash]
        let role = roles.first { role in sidebar.roleNodes.contains { $0.role == role } }
        return role.map(SidebarModel.title(for:)) ?? "Trash"
    }

    private static func names(_ keys: [SenderKey]) -> String {
        keys.count == 1 ? keys[0].title : "\(keys.count) senders"
    }

    // MARK: - Muted conversations

    func isMuted(_ row: MessageRow) -> Bool { row.threadID.map(screening.mutedThreads.contains) ?? false }

    /// - Parameter conversations: how many there are, if `ids` already has all their messages.
    func mute(_ ids: [MessageID], conversations: Int? = nil) {
        let count = conversations ?? ids.count
        let archives = capabilities.containerKind == .labels || sidebar.roleNodes.contains { $0.role == .archive }
        if archives, !search.isActive, selectedMailboxRole == .inbox { moveSelection(awayFrom: wholeConversations(ids, areWhole: conversations != nil)) }
        run(undoTitle: "Mute", done: count == 1 ? "Conversation muted" : "\(count) conversations muted") { try await $0.mute(ids) }
    }

    func unmute(_ ids: [MessageID], conversations: Int? = nil) {
        let count = conversations ?? ids.count, engine = self.engine
        Task {
            do {
                try await engine.unmute(ids)
                showActionToast(count == 1 ? "Conversation unmuted" : "\(count) conversations unmuted", canUndo: false)
            } catch { showNotice(ErrorText.describe(error)) }
        }
    }

    func canMute(_ row: MessageRow) -> Bool {
        guard !row.isDraft, row.threadID != nil else { return false }
        let role = RowActions(session: self).role
        return role != .trash && role != .junk && role != .drafts
    }

    /// The chosen rows, or the open one.
    private var decisionRows: [MessageRow] { hasSelection ? pickedRows : selectedRow.map { [$0] } ?? [] }

    var canMuteSelected: Bool { decisionRows.contains { canMute($0) || isMuted($0) } }

    /// All of them are muted already.
    var isSelectedMuted: Bool {
        let rows = decisionRows
        return !rows.isEmpty && rows.allSatisfy(isMuted)
    }

    /// Of a mixed selection, first all are muted, then all unmuted.
    func toggleMuteSelected() {
        guard canMuteSelected, let targets = selectedTargets else { return }
        if isSelectedMuted { unmute(targets.messages, conversations: targets.conversations) } else { mute(targets.messages, conversations: targets.conversations) }
    }

    // MARK: - The senders of what is chosen

    /// Whom the newest messages are from. Own addresses are left out.
    private func senders(of rows: [MessageRow]) -> [SenderKey] {
        var seen = Set<SenderKey>()
        return rows.compactMap { senderKey($0.from.first) }.filter { seen.insert($0).inserted }
    }

    func isBlocked(_ key: SenderKey) -> Bool { blockedKey(key) != nil }

    /// What blocks the sender: a decision about them or about their domain.
    private func blockedKey(_ key: SenderKey) -> SenderKey? {
        screening.policy.decisions(key.rawValue).flatMap { $0.value == .blocked ? $0.key : nil }
    }

    /// How many senders of the chosen rows, or of the open one, can be blocked. Rows the list has not loaded are not counted.
    var blockableCount: Int { senders(of: decisionRows).count { blockedKey($0) == nil } }

    var hasBlockedSenders: Bool { senders(of: decisionRows).contains { blockedKey($0) != nil } }

    func blockSelectedSenders() {
        let keys = selectedSenders().filter { blockedKey($0) == nil }
        guard !keys.isEmpty else { return }
        // As its button there: whoever waits has nothing else in Inbox.
        if isShowingScreener { block(keys, cleaning: true) } else { askToBlock(keys) }
    }

    func unblockSelectedSenders() { unblockWhatCovers(selectedSenders()) }

    /// Lifts what blocks them, which may be a decision about the whole domain.
    func unblockWhatCovers(_ senders: [SenderKey]) {
        var seen = Set<SenderKey>()
        let keys = senders.compactMap(blockedKey).filter { seen.insert($0).inserted }
        if !keys.isEmpty { unblock(keys) }
    }

    /// Also of the chosen conversations that the list has not been scrolled to.
    private func selectedSenders() -> [SenderKey] { senders(of: (try? store.rows(selectedNewest).fetchNow()) ?? []) }

    // MARK: - Notifications

    /// - Parameter notification: nil: as the settings say.
    func setNotification(_ notification: SenderNotification?, for senders: [SenderKey]) {
        let account = accountID
        savePreference { try await $0.setNotification(notification, for: senders, account: account) }
    }

    // MARK: - The Screener

    func setScreening(_ isOn: Bool) {
        if !isOn, isShowingScreener { openInbox() }
        let account = accountID
        savePreference { try await $0.setScreening(isOn, account: account) }
    }

    func setBlockedPlace(_ place: BlockedMailPlace) {
        let account = accountID
        savePreference { try await $0.setBlockedPlace(place, account: account) }
    }

    func setBlocksOnServer(_ value: Bool) {
        let account = accountID
        savePreference { try await $0.setBlocksOnServer(value, account: account) }
    }

    /// In place of the message list.
    var isShowingScreener: Bool { screening.isOpen && selectedMailboxID == nil }

    func openScreener() {
        search.clear()
        guard !isShowingScreener else { return }
        selectedMailboxID = nil
        selectedMessageID = nil
        resetSelection()
        place = nil
        screening.isOpen = true
    }

    /// Lets in whoever the key covers. Their messages leave the list of the Screener.
    func allowFromScreener(_ key: SenderKey) {
        moveSelection(awayFrom: screening.waiting.filter { key.covers($0.id) }.map(\.latest.id))
        allowSenders([key])
    }

    /// Who is open in the Screener.
    var openScreenedSender: SenderKey? {
        guard isShowingScreener, let id = selectedMessageID else { return nil }
        return screening.waiting.first { $0.latest.id == id }.flatMap { SenderKey(address: $0.id) }
    }

    /// Leaves the list and blocks the sender. Asks first where the reader would ask.
    func unsubscribeAndBlock(_ sender: ScreenedSender) {
        switch sender.unsubscribe?.offer.method {
        case let .oneClick(url, needsConfirmation: true):
            screening.question = .unsubscribe(sender, destination: url.host() ?? "the sender", byMessage: false)
        case let .mail(url):
            let address = url.absoluteString.dropFirst("mailto:".count).split(separator: "?").first.flatMap { String($0).removingPercentEncoding }
            screening.question = .unsubscribe(sender, destination: address ?? "the list", byMessage: true)
        case .oneClick, .page: confirmUnsubscribeAndBlock(sender)
        case nil: if let key = SenderKey(address: sender.id) { block([key], cleaning: true) }
        }
    }

    /// The user has agreed, or there was nothing to agree to. If leaving the list fails, the sender is not blocked: otherwise
    /// the user would not learn that they are still on it.
    func confirmUnsubscribeAndBlock(_ sender: ScreenedSender) {
        guard let key = SenderKey(address: sender.id) else { return }
        let engine = self.engine, id = sender.latest.id
        Task {
            do {
                if try await engine.unsubscribe(from: id) == nil, let page = sender.unsubscribe?.offer.web {
                    ExternalLinks.open(page)
                    showNotice("Finish unsubscribing on the page in your browser.")
                }
                block([key], cleaning: true)
            } catch {
                showNotice("Couldn’t unsubscribe, so the sender isn’t blocked yet. \(ErrorText.describe(error))")
            }
        }
    }
}
