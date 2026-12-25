import ZestCore
import ZestStore

// The tabs of Inbox. While there are none, nothing here does anything.
extension MailSession {
    /// The tabs are over the list: Inbox is open, and nothing is searched for.
    var isShowingSplits: Bool { messageList.isInbox && splits.isDivided && !search.isActive }

    /// The switch between Smart and Classic is over the list.
    var isShowingInboxMode: Bool { messageList.isInbox && !search.isActive && place == nil && !isShowingScreener }

    /// The tab whose messages the list has; nil: all of the mailbox.
    var shownTab: InboxTab? { messageList.isInbox && splits.isDivided ? splits.tab(splits.selected) ?? InboxTab() : nil }

    /// Hands the messages of the chosen tab over to the list.
    func splitsChanged() {
        messageList.setTab(splits.isDivided ? .init(split: splits.selected, messages: splits.tab(splits.selected)?.messages) : nil,
                           returned: splits.returnedHere(schedule.returned))
    }

    func selectSplit(_ id: SplitID?) {
        guard splits.selected != id, id == nil || splits.split(id) != nil else { return }
        // Another list: what was open or chosen is not in it.
        selectedMessageID = nil
        resetSelection()
        splits.select(id)
        splitsChanged()
    }

    /// Tab and ⇧Tab, around the circle.
    /// - Returns: false if there is nothing to go through.
    @discardableResult
    func selectAdjacentSplit(_ offset: Int) -> Bool {
        guard isShowingSplits else { return false }
        let order = splits.order, index = order.firstIndex(of: splits.selected) ?? 0
        selectSplit(order[(index + offset + order.count) % order.count])
        return true
    }

    /// From anywhere in the mail.
    func openSplit(_ id: SplitID?) {
        openInbox()
        selectSplit(id)
    }

    // MARK: - The editor

    func newSplit(query: String = "") { splits.editing = InboxSplit(name: "", query: query) }

    func editSelectedSplit() { splits.editing = splits.split(splits.selected) }
    func askToDeleteSelectedSplit() { splits.deletion = splits.split(splits.selected) }

    /// The search in the field as a tab.
    func saveSearchAsSplit() {
        guard canSaveSearchAsSplit else { return }
        newSplit(query: search.wholeQuery)
    }

    var canSaveSearchAsSplit: Bool { search.isActive && !search.isIncomplete }

    /// - Parameter opens: show the new tab.
    func saveSplit(_ split: InboxSplit, opens: Bool) async {
        guard split.id.rawValue == 0 else { return await splits.save(split) }
        guard let id = await splits.add(split) else { return }
        if opens { openSplit(id) }
    }

    /// The domain of the mailbox; nil if anybody can have an address there.
    var ownDomain: String? {
        guard let key = SenderKey(address: email), !key.isPublicDomain else { return nil }
        return key.domain
    }
}
