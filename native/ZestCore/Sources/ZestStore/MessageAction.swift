import ZestCore

/// An action on one message in local identifiers. Stored in the queue as JSON.
public enum MessageAction: Hashable, Sendable, Codable {
    case setRead(Bool)
    case setFlagged(Bool)
    case archive
    case trash
    case move(to: MailboxID)
    case addLabel(MailboxID)
    case removeLabel(MailboxID)
    /// Exactly these containers are added and removed, whatever their role. Labels only. The ids are sorted, so that the
    /// same change of different messages is the same action.
    case relabel(add: [MailboxID], remove: [MailboxID])
    /// Nothing can follow this action. While it waits, the message is in the database but is not shown anywhere.
    case deletePermanently

    /// Changes the whole position of the message (in folder mode together with the server id).
    package var isLocation: Bool {
        switch self {
        case .archive, .trash, .move: true
        case .setRead, .setFlagged, .addLabel, .removeLabel, .relabel, .deletePermanently: false
        }
    }

    /// Both are marks of the same kind, and the order between them does not matter: the last one applies.
    func supersedesFlag(_ other: MessageAction) -> Bool {
        switch (self, other) {
        case (.setRead, .setRead), (.setFlagged, .setFlagged): true
        default: false
        }
    }

    var isLabel: Bool {
        switch self {
        case .addLabel, .removeLabel, .relabel: true
        default: false
        }
    }
}

/// What both actions and the server can change.
struct MessageState: Hashable, Sendable, Codable {
    var isRead: Bool
    var isFlagged: Bool
    var mailboxes: Set<MailboxID>
}

/// Predicts the result of actions. Knows only the kind of containers and the roles, not the provider.
struct ActionRules: Sendable {
    var kind: ContainerKind
    var roles: [MailboxRole: MailboxID]

    func apply(_ action: MessageAction, to state: MessageState) -> MessageState {
        var state = state
        switch action {
        case let .setRead(value):
            state.isRead = value
        case let .setFlagged(value):
            state.isFlagged = value
            normalize(&state)
        case .archive:
            switch kind {
            case .labels:
                if let inbox = roles[.inbox] { state.mailboxes.remove(inbox) }
                normalize(&state)
            case .folders:
                if let archive = roles[.archive] { state.mailboxes = [archive] }
            }
        case .trash:
            if let trash = roles[.trash] { state.mailboxes = [trash] }
        case let .move(target):
            place(&state, in: target)
        case let .addLabel(target):
            if target == roles[.flagged] {
                state.isFlagged = true
            } else if [.inbox, .junk, .trash].contains(where: { roles[$0] == target }) {
                place(&state, in: target)
            } else {
                state.mailboxes.insert(target)
            }
            normalize(&state)
        case let .removeLabel(target):
            if target == roles[.flagged] { state.isFlagged = false } else { state.mailboxes.remove(target) }
            normalize(&state)
        case let .relabel(added, removed):
            state.mailboxes.subtract(removed)
            state.mailboxes.formUnion(added)
            normalize(&state)
        case .deletePermanently:
            state.mailboxes = []
        }
        return state
    }

    func replay(_ actions: some Sequence<MessageAction>, over state: MessageState) -> MessageState {
        actions.reduce(state) { apply($1, to: $0) }
    }

    /// In folder mode, the only container the action moves the message to.
    func destination(of action: MessageAction) -> MailboxID? {
        switch action {
        case .archive: roles[.archive]
        case .trash: roles[.trash]
        case let .move(target): target
        case .setRead, .setFlagged, .addLabel, .removeLabel, .relabel, .deletePermanently: nil
        }
    }

    /// Containers that follow from the other ones and from the flag.
    private var computed: Set<MailboxID> {
        kind == .labels ? Set([MailboxRole.all, .flagged].compactMap { roles[$0] }) : []
    }

    /// The action that takes back what an earlier one did to the containers: `before` and `after` are the message then,
    /// `current` is the message now. Later changes of other containers stay. nil: there is nothing to take back.
    func inverse(before: Set<MailboxID>, after: Set<MailboxID>, current: Set<MailboxID>) -> MessageAction? {
        guard before != after else { return nil }
        if kind == .folders {
            guard before != current, let folder = before.first else { return nil }
            return folder == roles[.trash] ? .trash : .move(to: folder)
        }
        let add = before.subtracting(after).subtracting(current).subtracting(computed)
        if let trash = roles[.trash], add.contains(trash) { return .trash }
        var remove = after.subtracting(before).intersection(current)
        // Inbox, Junk and Trash exclude each other.
        let places = Set([MailboxRole.inbox, .junk, .trash].compactMap { roles[$0] })
        if !add.isDisjoint(with: places) { remove.formUnion(current.intersection(places)) }
        remove.subtract(computed)
        guard !add.isEmpty || !remove.isEmpty else { return nil }
        let sorted = { (ids: Set<MailboxID>) in ids.sorted { $0.rawValue < $1.rawValue } }
        return .relabel(add: sorted(add), remove: sorted(remove))
    }

    private func place(_ state: inout MessageState, in target: MailboxID) {
        if kind == .folders || target == roles[.trash] {
            state.mailboxes = [target]
        } else {
            state.mailboxes.subtract([MailboxRole.inbox, .junk, .trash].compactMap { roles[$0] })
            state.mailboxes.insert(target)
            normalize(&state)
        }
    }

    /// Labels: containers with the flagged and all roles are computed, messages from Trash and Junk are not
    /// visible in them.
    private func normalize(_ state: inout MessageState) {
        guard kind == .labels else { return }
        let hidden = [MailboxRole.trash, .junk].contains { role in roles[role].map(state.mailboxes.contains) ?? false }
        func set(_ role: MailboxRole, _ present: Bool) {
            guard let id = roles[role] else { return }
            if present { state.mailboxes.insert(id) } else { state.mailboxes.remove(id) }
        }
        set(.all, !hidden)
        set(.flagged, !hidden && state.isFlagged)
    }

    // MARK: - Collapsing

    /// Adds `new` to the message's unsent actions and drops the unnecessary ones.
    ///
    /// - `base`: the state of the message after everything already sent or being sent. What is sent must not be
    ///   touched.
    /// - Returns which of `queued` stay (by index) and whether `new` has to be added.
    func collapse(_ queued: [MessageAction], adding new: MessageAction, base: MessageState) -> (keep: [Int], addNew: Bool) {
        if new == .deletePermanently { return ([], true) }
        var items = queued.enumerated().map { (index: $0.offset, action: $0.element) }

        // 1. The new action makes earlier ones pointless.
        switch new {
        case .setRead:
            items.removeAll { if case .setRead = $0.action { true } else { false } }
        case .setFlagged:
            items.removeAll { if case .setFlagged = $0.action { true } else { false } }
        case let .addLabel(id), let .removeLabel(id):
            // Don't look beyond a move: it could have changed this same label.
            let start = (items.lastIndex { $0.action.isLocation }).map { $0 + 1 } ?? 0
            let tail = items[start...].filter { $0.action != .addLabel(id) && $0.action != .removeLabel(id) }
            items = Array(items[..<start]) + tail
        case .trash:
            items.removeAll { $0.action.isLocation || $0.action.isLabel }
        case .relabel, .deletePermanently:
            break
        case .archive, .move:
            items.removeAll { $0.action.isLocation && (kind == .folders || $0.action == .archive) }
        }
        items.append((index: -1, action: new))

        // 2. If the outcome for some property equals the original one, there is nothing to send for it.
        let final = replay(items.map(\.action), over: base)
        if final.isRead == base.isRead {
            items.removeAll { if case .setRead = $0.action { true } else { false } }
        }
        if final.isFlagged == base.isFlagged {
            items.removeAll { if case .setFlagged = $0.action { true } else { false } }
        }
        let withoutFlagged = { (state: MessageState) in
            state.mailboxes.subtracting([roles[.flagged]].compactMap { $0 })
        }
        if withoutFlagged(final) == withoutFlagged(base) {
            items.removeAll { $0.action.isLocation || $0.action.isLabel }
        }
        // 3. The new action changes nothing on top of the remaining ones.
        if let last = items.last, last.index == -1 {
            let before = replay(items.dropLast().map(\.action), over: base)
            if apply(new, to: before) == before { items.removeLast() }
        }
        return (items.map(\.index).filter { $0 >= 0 }, items.contains { $0.index == -1 })
    }
}
