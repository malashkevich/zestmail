import AppKit
import SwiftUI
import ZestCore
import ZestStore

// The one list of the app's commands. The Message menu, the other menu items with a key, the command palette (⌘K), the
// buttons for a selection and Settings → Shortcuts are all made from it.
//
// To add a command, add one line to `CommandRegistry.all`:
//
//     .init("message.labels", "Labels…", .message, for: .conversations, key: "L", icon: "tag", menu: 3, isBulk: true,
//           keywords: "tag categorize", when: { $0.session.capabilities.customLabels }) { $0.session.pickMailboxForSelected(.labels) },
//
// - The id is stable: recent commands are remembered by it.
// - `for:` says when it applies. `.conversations`: on what `MailSession.selectedTargets` gives, the selection or else the
//   open conversation. `.openMessage`: needs a single open message. `.mail`: the mail is on the screen. `.app`: always.
// - `when:` hides it where it makes no sense, for example without a backend capability; `isEnabled:` dims it.
// - `menu:` puts it in the Message menu, in the group with this number. `isBulk:` puts it in the pane of a selection.
// - `name:` is for a title that depends on the state; `title` is then what Settings → Shortcuts shows.
// - `key:` and `keys:` only show plain letters: they are handled in `MailSession.handleKey` (add the key there) and, for the
//   focused list, in `MessageListView.handle`. `shortcut:` is a real key equivalent; its menu item is a `CommandButton`.
//
// Commands that depend on data, one per mailbox for example, come from `CommandRegistry.providers`.

/// What a command works with. There is always a mailbox: without one the app shows only the sign-in screen.
@MainActor
struct CommandContext {
    let model: AppModel
    let session: MailSession
    /// nil: nothing is selected, or the calendar is on the screen.
    let actions: RowActions?
    let marks: MailSession.Marks

    init?(_ model: AppModel) {
        guard let session = model.session else { return nil }
        self.model = model
        self.session = session
        let isMail = model.section == .mail
        actions = isMail ? session.openActions : nil
        marks = isMail ? session.marks : .init()
    }

    var isMail: Bool { model.section == .mail }

    /// The open mailbox, if it is Trash or Spam.
    var mailboxToEmpty: MailboxNode? {
        guard let id = session.selectedMailboxID, let node = session.sidebar.node(for: id), session.canEmpty(node) else { return nil }
        return node
    }

    /// The tab of Inbox on the screen, if it is not the main one.
    var openSplit: InboxSplit? { session.isShowingSplits ? session.splits.split(session.splits.selected) : nil }

    /// The open mailbox, if it is the user's own and can be renamed or deleted.
    var mailboxToManage: MailboxNode? {
        guard !session.search.isActive, let id = session.selectedMailboxID, let node = session.sidebar.node(for: id), session.canManage(node) else { return nil }
        return node
    }

    /// The open message is not what the user has in mind in a window of another kind.
    func inMailWindow(_ action: (MailSession) -> Void) {
        guard NSApp.keyWindow?.isMailWindow == true else { return NSSound.beep() }
        action(session)
    }
}

@MainActor
struct AppCommand: Identifiable {
    enum Section: String, CaseIterable {
        case message = "Message", writing = "Write", list = "List", go = "Go To", app = "App", settings = "Settings"
    }

    enum Scope { case conversations, openMessage, mail, app }

    let id: String
    let title: String
    let section: Section
    let scope: Scope
    let keys: (AppPreferences) -> [String]
    let shortcut: KeyboardShortcut?
    let icon: String
    let menu: Int?
    let isBulk: Bool
    let keywords: String
    private let name: ((CommandContext) -> String)?
    private let condition: (CommandContext) -> Bool
    private let enabled: (CommandContext) -> Bool
    private let action: (CommandContext) -> Void

    init(_ id: String, _ title: String, _ section: Section, for scope: Scope, key: String? = nil, keys: ((AppPreferences) -> [String])? = nil,
         shortcut: KeyboardShortcut? = nil, icon: String = "command", menu: Int? = nil, isBulk: Bool = false, keywords: String = "",
         name: ((CommandContext) -> String)? = nil, when condition: @escaping (CommandContext) -> Bool = { _ in true },
         isEnabled: @escaping (CommandContext) -> Bool = { _ in true }, perform: @escaping (CommandContext) -> Void) {
        self.id = id; self.title = title; self.section = section; self.scope = scope
        self.keys = keys ?? { _ in [key ?? shortcut?.text].compactMap { $0 } }
        self.shortcut = shortcut; self.icon = icon; self.menu = menu; self.isBulk = isBulk; self.keywords = keywords
        self.name = name; self.condition = condition; enabled = isEnabled; action = perform
    }

    func title(_ context: CommandContext) -> String { name?(context) ?? title }

    /// It makes sense in this place, though perhaps not at this moment.
    func isShown(_ context: CommandContext) -> Bool { (scope == .app || context.isMail) && condition(context) }

    func isEnabled(_ context: CommandContext) -> Bool {
        let hasSubject = switch scope {
        case .conversations: context.session.hasTarget
        case .openMessage: context.session.selectedMessageID != nil
        case .mail, .app: true
        }
        return isShown(context) && hasSubject && enabled(context)
    }

    /// The state is read anew: a menu may have been drawn a while ago.
    func perform(in model: AppModel) {
        guard let context = CommandContext(model), scope == .app || context.isMail else { return }
        action(context)
    }
}

@MainActor
enum CommandRegistry {
    static let all: [AppCommand] = [
        // Writing
        .init("mail.compose", "New Message", .writing, for: .app, key: "C", icon: "square.and.pencil", keywords: "compose write email mail") { $0.session.compose() },
        .init("message.reply", "Reply", .writing, for: .openMessage, keys: { [$0.replyKey == .sender ? "R" : "A"] }, icon: "arrowshape.turn.up.left", menu: 0,
              keywords: "answer respond") { $0.session.reply(.reply) },
        .init("message.replyAll", "Reply All", .writing, for: .openMessage, keys: { [$0.replyKey == .sender ? "A" : "R"] }, icon: "arrowshape.turn.up.left.2", menu: 0,
              keywords: "answer respond everyone") { $0.session.reply(.replyAll) },
        .init("message.forward", "Forward", .writing, for: .openMessage, key: "F", icon: "arrowshape.turn.up.right", menu: 0, keywords: "send on") { $0.session.reply(.forward) },

        // Message
        .init("message.archive", "Archive", .message, for: .conversations, key: "E", icon: "archivebox", menu: 1, isBulk: true, keywords: "done remove from inbox",
              when: { $0.actions?.canArchive ?? true }) { $0.session.archiveSelected() },
        .init("message.trash", "Move to Trash", .message, for: .conversations, keys: { _ in ["⌫", "#"] }, icon: "trash", menu: 1, isBulk: true, keywords: "delete remove bin",
              when: { $0.actions?.canDeletePermanently != true }, isEnabled: { $0.actions?.canTrash == true }) { $0.session.trashSelected() },
        .init("message.deletePermanently", "Delete Permanently…", .message, for: .conversations, keys: { _ in ["⌫", "#"] }, icon: "trash", menu: 1, isBulk: true,
              keywords: "erase forever remove", when: { $0.actions?.canDeletePermanently == true }) { $0.session.trashSelected() },
        .init("message.spam", "Mark as Spam", .message, for: .conversations, key: "!", icon: "xmark.bin", menu: 1, isBulk: true, keywords: "junk not spam",
              name: { $0.actions?.isJunk == true ? "Not Spam" : "Mark as Spam" }, when: { $0.actions?.role != .trash },
              isEnabled: { $0.actions.map { $0.canMarkJunk || $0.isJunk } ?? false }) { $0.session.toggleJunkSelected() },
        .init("message.restore", "Move to Inbox", .message, for: .conversations, icon: "tray.and.arrow.down", menu: 1, isBulk: true, keywords: "restore recover undelete",
              when: { $0.actions?.role == .trash }) { $0.session.restoreSelected() },
        .init("message.read", "Mark as Read or Unread", .message, for: .conversations, key: "U", icon: "envelope.open", menu: 2, isBulk: true, keywords: "seen unseen new",
              name: { $0.marks.hasUnread ? "Mark as Read" : "Mark as Unread" }) { $0.session.toggleReadSelected() },
        .init("message.unread", "Mark as Unread", .message, for: .conversations, icon: "envelope.badge", menu: 2, isBulk: true, keywords: "unseen new",
              when: { $0.session.hasSelection && $0.marks.hasUnread && $0.marks.hasRead }) { $0.session.setReadPicked(false) },
        .init("message.flag", "Flag", .message, for: .conversations, key: "S", icon: "flag", menu: 2, isBulk: true, keywords: "star unstar unflag important",
              name: { $0.marks.hasFlagged && !($0.session.hasSelection && $0.marks.hasUnflagged) ? "Remove Flag" : "Flag" }) { $0.session.toggleFlaggedSelected() },
        .init("message.unflag", "Remove Flag", .message, for: .conversations, icon: "flag.slash", menu: 2, isBulk: true, keywords: "unstar unflag",
              when: { $0.session.hasSelection && $0.marks.hasFlagged && $0.marks.hasUnflagged }) { $0.session.setFlaggedPicked(false) },
        .init("message.snooze", "Snooze, or Remind If No Reply", .message, for: .conversations, key: "H", icon: "clock", menu: 3, isBulk: true,
              keywords: "later postpone remind reminder tomorrow", name: { $0.session.remindsInsteadOfSnoozing ? "Remind If No Reply…" : "Snooze…" },
              when: { $0.session.capabilities.managesMailboxes || $0.session.canRemindSelected },
              isEnabled: { $0.session.canSnoozeSelected || $0.session.canRemindSelected }) { $0.session.pickLaterForSelected() },
        .init("message.unsnooze", "Unsnooze", .message, for: .conversations, icon: "tray.and.arrow.down", menu: 3, isBulk: true, keywords: "return to inbox now wake",
              when: { $0.session.canUnsnoozeSelected }) { $0.session.unsnoozeSelected() },
        // Where H snoozes, a reminder is still possible.
        .init("message.remind", "Remind If No Reply…", .message, for: .conversations, icon: "bell", menu: 3, isBulk: true, keywords: "reminder follow up later",
              when: { $0.session.canSnoozeSelected && $0.session.canRemindSelected }) { $0.session.pickLaterForSelected(.remind) },
        .init("message.move", "Move to…", .message, for: .conversations, key: "V", icon: "folder", menu: 3, isBulk: true, keywords: "folder file mailbox",
              isEnabled: { $0.actions?.canMove == true }) { $0.session.pickMailboxForSelected(.move) },
        .init("message.labels", "Labels…", .message, for: .conversations, key: "L", icon: "tag", menu: 3, isBulk: true, keywords: "tag categorize",
              when: { $0.session.capabilities.customLabels }, isEnabled: { $0.actions?.canLabel == true }) { $0.session.pickMailboxForSelected(.labels) },
        .init("message.toPeople", "Move to People", .message, for: .conversations, icon: "person", keywords: "smart inbox section category",
              when: { $0.session.canCategorizeSelected }) { $0.session.setCategoryOfSelected(.people) },
        .init("message.toNotifications", "Move to Notifications", .message, for: .conversations, icon: "bell", keywords: "smart inbox section category",
              when: { $0.session.canCategorizeSelected }) { $0.session.setCategoryOfSelected(.notifications) },
        .init("message.toNewsletters", "Move to Newsletters", .message, for: .conversations, icon: "newspaper", keywords: "smart inbox section category",
              when: { $0.session.canCategorizeSelected }) { $0.session.setCategoryOfSelected(.newsletters) },
        // On an invitation M answers "maybe".
        .init("message.mute", "Mute or Unmute", .message, for: .conversations, key: "M", icon: "bell.slash", menu: 4, isBulk: true,
              keywords: "conversation thread silence ignore", name: { $0.session.isSelectedMuted ? "Unmute" : "Mute" },
              isEnabled: { $0.session.canMuteSelected }) { $0.session.toggleMuteSelected() },
        .init("message.block", "Block Sender…", .message, for: .conversations, icon: "hand.raised", menu: 4, isBulk: true, keywords: "ban address spam",
              name: { $0.session.blockableCount > 1 ? "Block Senders…" : "Block Sender…" }, when: { $0.session.blockableCount > 0 || !$0.session.hasBlockedSenders }, isEnabled: { $0.session.blockableCount > 0 }) { $0.session.blockSelectedSenders() },
        .init("message.unblock", "Unblock Sender", .message, for: .conversations, icon: "hand.raised.slash", menu: 4, isBulk: true, keywords: "unban address",
              when: { $0.session.hasBlockedSenders }) { $0.session.unblockSelectedSenders() },
        .init("message.allow", "Allow Sender", .message, for: .openMessage, icon: "person.crop.circle.badge.checkmark", menu: 4, keywords: "screener let in accept",
              when: { $0.session.isShowingScreener }, isEnabled: { $0.session.openScreenedSender != nil }) { context in
                  if let sender = context.session.openScreenedSender { context.session.allowFromScreener(sender) }
              },
        .init("message.createEvent", "Create Event…", .message, for: .openMessage, shortcut: .init("e", modifiers: [.command, .shift]), icon: "calendar.badge.plus", menu: 6,
              keywords: "calendar meeting appointment", isEnabled: { $0.session.eventCommand == .available }) { $0.session.createEvent() },
        .init("message.print", "Print…", .message, for: .openMessage, shortcut: .init("p"), icon: "printer") { $0.inMailWindow { $0.printMessage() } },
        .init("message.printConversation", "Print Conversation…", .message, for: .openMessage, shortcut: .init("p", modifiers: [.command, .option]), icon: "printer",
              keywords: "thread") { $0.inMailWindow { $0.printMessage(wholeConversation: true) } },
        .init("message.pdf", "Export as PDF…", .message, for: .openMessage, icon: "doc", keywords: "save") { $0.inMailWindow { $0.exportPDF() } },
        .init("message.conversationPDF", "Export Conversation as PDF…", .message, for: .openMessage, icon: "doc", keywords: "save thread") { $0.inMailWindow { $0.exportPDF(wholeConversation: true) } },
        .init("message.saveOriginal", "Save Original…", .message, for: .openMessage, icon: "square.and.arrow.down", keywords: "eml export file") { $0.inMailWindow { $0.saveOriginal() } },
        .init("message.headers", "Show All Headers", .message, for: .openMessage, icon: "list.bullet.rectangle") { $0.inMailWindow { $0.showSource(headersOnly: true) } },
        .init("message.source", "View Source", .message, for: .openMessage, shortcut: .init("u", modifiers: [.command, .option]), icon: "chevron.left.forwardslash.chevron.right",
              keywords: "raw html") { $0.inMailWindow { $0.showSource() } },

        // List
        .init("list.select", "Select Conversation", .list, for: .mail, key: "X", icon: "checkmark.circle", keywords: "choose pick toggle",
              when: { $0.session.canSelectRows }) { $0.session.toggleSelectionAtCursor() },
        .init("list.selectAll", "Select All", .list, for: .mail, key: "⌘A", icon: "checklist", menu: 5, keywords: "choose everything conversations",
              isEnabled: { $0.session.canSelectRows }) { $0.session.selectAllRows() },
        .init("list.clearSelection", "Clear Selection", .list, for: .mail, key: "Esc", icon: "xmark.circle", keywords: "deselect none",
              when: { $0.session.hasSelection }) { $0.session.clearSelection() },
        .init("list.markAllRead", "Mark All as Read", .list, for: .mail, icon: "envelope.open.fill", menu: 5, keywords: "seen everything clear unread",
              isEnabled: { $0.session.canMarkAllRead }) { $0.session.markAllRead() },
        markSectionRead(.important),
        markSectionRead(.people),
        markSectionRead(.notifications),
        markSectionRead(.newsletters),
        .init("list.smart", "Smart Inbox", .list, for: .mail, icon: "sparkles", keywords: "sections people notifications newsletters categories mode",
              when: { $0.session.isShowingInboxMode && $0.session.messageList.inbox.mode != .smart }) { $0.session.setInboxMode(.smart) },
        .init("list.classic", "Classic Inbox", .list, for: .mail, icon: "tray", keywords: "sections new seen mode",
              when: { $0.session.isShowingInboxMode && $0.session.messageList.inbox.mode != .newest }) { $0.session.setInboxMode(.newest) },
        .init("list.undo", "Undo", .list, for: .mail, key: "⌘Z", icon: "arrow.uturn.backward", menu: 5, keywords: "revert take back",
              name: { $0.session.lastUndoTitle.map { "Undo \($0)" } ?? "Undo" }, isEnabled: { $0.session.lastUndoTitle != nil }) { $0.session.undoLastAction() },
        .init("list.empty", "Empty Mailbox…", .list, for: .mail, icon: "trash.slash", menu: 5, keywords: "delete everything trash junk spam",
              name: { "Empty \($0.session.selectedMailboxTitle)…" }, when: { $0.mailboxToEmpty != nil }) { context in
                  if let node = context.mailboxToEmpty { context.session.askToEmpty(node) }
              },
        .init("mailbox.new", "New Folder or Label…", .list, for: .mail, icon: "folder.badge.plus", keywords: "create add folder label mailbox",
              name: { "New \($0.session.mailboxWord)…" }, when: { $0.session.capabilities.managesMailboxes }) { $0.session.askForNewMailbox() },
        .init("mailbox.rename", "Rename Folder or Label…", .list, for: .mail, icon: "pencil", keywords: "folder label mailbox name",
              name: { "Rename “\($0.session.selectedMailboxTitle)”…" }, when: { $0.mailboxToManage != nil }) { context in
                  if let node = context.mailboxToManage { context.session.askToRename(node) }
              },
        .init("mailbox.delete", "Delete Folder or Label…", .list, for: .mail, icon: "folder.badge.minus", keywords: "remove folder label mailbox",
              name: { "Delete “\($0.session.selectedMailboxTitle)”…" }, when: { $0.mailboxToManage != nil }) { context in
                  if let node = context.mailboxToManage { context.session.askToDelete(node) }
              },
        .init("list.search", "Search Mail", .list, for: .mail, key: "/", icon: "magnifyingglass", keywords: "find",
              // It has no field.
              when: { !$0.session.isShowingScreener }) { $0.session.focus(.search) },
        .init("list.clearSearch", "Clear Search", .list, for: .mail, key: "Esc", icon: "xmark.circle", keywords: "close",
              when: { $0.session.search.isActive }) { $0.session.search.clear() },

        .init("split.new", "New Split…", .list, for: .mail, icon: "rectangle.stack.badge.plus", keywords: "add create inbox tab divide") { $0.session.newSplit() },
        .init("split.saveSearch", "Save Search as Split…", .list, for: .mail, icon: "rectangle.stack.badge.plus", keywords: "inbox tab query",
              when: { $0.session.search.isActive }, isEnabled: { $0.session.canSaveSearchAsSplit }) { $0.session.saveSearchAsSplit() },
        .init("split.edit", "Edit Split…", .list, for: .mail, icon: "pencil", keywords: "inbox tab change rename query",
              name: { "Edit Split “\($0.session.splits.title(of: $0.session.splits.selected))”…" }, when: { $0.openSplit != nil }) { $0.session.editSelectedSplit() },
        .init("split.delete", "Delete Split…", .list, for: .mail, icon: "rectangle.stack.badge.minus", keywords: "remove inbox tab",
              name: { "Delete Split “\($0.session.splits.title(of: $0.session.splits.selected))”…" }, when: { $0.openSplit != nil }) {
                  $0.session.askToDeleteSelectedSplit()
              },
        .init("split.next", "Next Split", .list, for: .mail, keys: { _ in ["Tab", "⌃Tab"] }, icon: "arrow.right", keywords: "inbox tab switch",
              when: { $0.session.isShowingSplits }) { $0.session.selectAdjacentSplit(1) },
        .init("split.previous", "Previous Split", .list, for: .mail, keys: { _ in ["⇧Tab", "⌃⇧Tab"] }, icon: "arrow.left", keywords: "inbox tab switch",
              when: { $0.session.isShowingSplits }) { $0.session.selectAdjacentSplit(-1) },

        // Go to
        .init("go.mail", "Mail", .go, for: .app, shortcut: .init("1", modifiers: [.command, .option]), icon: "envelope", keywords: "go to open inbox messages",
              isEnabled: { !$0.isMail }) { $0.model.section = .mail },
        .init("go.calendar", "Calendar", .go, for: .app, shortcut: .init("2", modifiers: [.command, .option]), icon: "calendar", keywords: "go to open events agenda schedule",
              isEnabled: { $0.isMail }) { $0.model.section = .calendar },
        .init("go.contacts", "Contacts", .go, for: .app, shortcut: .init("3", modifiers: [.command, .option]), icon: "person.crop.circle", keywords: "go to open people address book") { $0.model.showWindow(ContactsView.windowID) },
        .init("go.subscriptions", "Subscriptions", .go, for: .app, shortcut: .init("4", modifiers: [.command, .option]), icon: "newspaper",
              keywords: "go to open mailing lists newsletters unsubscribe bulk") { $0.model.showSubscriptions() },
        .init("go.screener", "Go to Screener", .go, for: .app, icon: "person.crop.circle.badge.questionmark", keywords: "open show new senders first time",
              when: { $0.session.screening.policy.isScreening }, isEnabled: { !$0.isMail || !$0.session.isShowingScreener }) { context in
                  context.model.section = .mail
                  context.session.openScreener()
              },
        .init("go.snoozed", "Go to Snoozed", .go, for: .app, icon: "clock", keywords: "open show later", when: { $0.session.sidebar.snoozedID != nil },
              isEnabled: { !$0.isMail || $0.session.search.isActive || $0.session.selectedMailboxID != $0.session.sidebar.snoozedID }) { context in
                  context.model.section = .mail
                  context.session.search.clear()
                  context.session.selectedMailboxID = context.session.sidebar.snoozedID
              },
        place(.scheduled, keywords: "open show send later outbox"),
        place(.reminders, keywords: "open show no reply follow up"),

        // App
        .init("app.palette", "Command Palette", .app, for: .app, shortcut: .init("k"), when: { !$0.model.palette.isOpen }) { $0.model.palette.toggle() },
        .init("app.new", "New Message or Event", .app, for: .app, shortcut: .init("n"), icon: "plus", name: { $0.isMail ? "New Message" : "New Event" },
              when: { !$0.isMail }) { context in
                  if context.isMail { return context.session.compose() }
                  context.model.showMainWindow()
                  context.model.calendar?.editor.newEvent()
              },
        .init("app.quickAdd", "Quick Add Event", .app, for: .app, shortcut: .init("n", modifiers: [.command, .shift]), icon: "calendar.badge.plus",
              keywords: "new create calendar meeting", when: { $0.model.calendar != nil }) { $0.model.quickAddEvent() },
        .init("app.refresh", "Refresh", .app, for: .app, shortcut: .init("r"), icon: "arrow.clockwise", keywords: "check mail sync get new reload") { $0.model.refresh() },
        .init("app.hubspot", "Show or Hide HubSpot", .app, for: .mail, key: "⇧H", icon: "sidebar.right", keywords: "crm panel",
              when: { $0.session.hubspot?.isOffered == true }) { $0.session.hubspot?.toggle() },
        .init("app.person", "Show or Hide Person", .app, for: .mail, key: "⇧P", icon: "person.crop.square", keywords: "sender contact panel people notes files") {
            $0.session.person.toggle()
        },
        .init("app.addAccount", "Add Account…", .app, for: .app, icon: "plus.circle", keywords: "mailbox sign in login gmail imap", isEnabled: { !$0.model.isAddingAccount }) { $0.model.addAccount() },
    ]

    /// The round button of a section in a Smart inbox.
    private static func markSectionRead(_ kind: ListSection.Kind) -> AppCommand {
        .init("list.markRead.\(kind.rawValue)", "Mark \(kind.title) as Read", .list, for: .mail, icon: kind.symbol, keywords: "all seen clear unread section",
              when: { $0.session.canMarkRead(kind) }) { $0.session.markRead(kind) }
    }

    /// As in the sidebar, only while there is something in the list.
    private static func place(_ place: SchedulePlace, keywords: String) -> AppCommand {
        .init(place == .scheduled ? "go.scheduled" : "go.reminders", "Go to \(place.title)", .go, for: .app, icon: place.systemImage, keywords: keywords,
              when: { $0.session.isShown(place) }, isEnabled: { !$0.isMail || $0.session.search.isActive || $0.session.place != place }) { context in
            context.model.section = .mail
            context.session.show(place)
        }
    }

    /// Commands made from data. In the order they are shown when nothing is typed.
    static let providers: [@MainActor (CommandContext) -> [AppCommand]] = [splits, mailboxes, accounts, settings]

    static func command(_ id: String) -> AppCommand {
        guard let command = all.first(where: { $0.id == id }) else { preconditionFailure("no command \(id)") }
        return command
    }

    private static func splits(_ context: CommandContext) -> [AppCommand] {
        let session = context.session
        guard session.splits.isDivided else { return [] }
        return session.splits.order.map { id in
            .init("split.\(session.key).\(id.map { String($0.rawValue) } ?? "main")", "Go to Split “\(session.splits.title(of: id))”", .go, for: .app,
                  icon: session.splits.split(id)?.symbol ?? "tray", keywords: "open show inbox tab",
                  isEnabled: { !$0.isMail || !$0.session.isShowingSplits || $0.session.splits.selected != id }) {
                $0.model.section = .mail
                $0.session.openSplit(id)
            }
        }
    }

    private static func mailboxes(_ context: CommandContext) -> [AppCommand] {
        let session = context.session
        func command(_ node: MailboxNode, path: String) -> AppCommand {
            // By name: the ids of the database differ from Mac to Mac.
            .init("mailbox.\(session.key).\(node.role?.rawValue ?? path)", "Go to \(path)", .go, for: .app, icon: node.systemImage,
                  keywords: "open show mailbox \(node.role == nil ? (node.kind == .labels ? "label" : "folder") : "")",
                  isEnabled: { !$0.isMail || $0.session.search.isActive || $0.session.selectedMailboxID != node.id }) {
                $0.model.section = .mail
                $0.session.search.clear()
                $0.session.selectedMailboxID = node.id
            }
        }
        func user(_ nodes: [MailboxNode], under parent: String) -> [AppCommand] {
            nodes.flatMap { node in
                let path = parent + node.title
                return [command(node, path: path)] + user(node.children ?? [], under: path + " / ")
            }
        }
        return session.sidebar.roleNodes.map { command($0, path: $0.title) } + user(session.sidebar.userNodes, under: "")
    }

    private static func accounts(_ context: CommandContext) -> [AppCommand] {
        guard context.model.sessions.count > 1 else { return [] }
        return context.model.sessions.enumerated().map { index, session in
            .init("account.\(session.key)", "Switch to \(session.name.text)", .go, for: .app, key: index < 9 ? "⌘\(index + 1)" : nil, icon: "at",
                  keywords: "account mailbox", isEnabled: { $0.session !== session }) { [weak session] in
                if let session { $0.model.show(session) }
            }
        }
    }

    private static func settings(_ context: CommandContext) -> [AppCommand] {
        SettingsPane.allCases.map { pane in
            .init("settings.\(pane.rawValue)", "Settings: \(pane.title)", .settings, for: .app, key: pane == .general ? "⌘," : nil, icon: pane.systemImage,
                  keywords: "preferences options \(pane.keywords)") {
                $0.model.settingsPane = pane
                $0.model.openSettings()
            }
        }
    }
}

private extension SettingsPane {
    /// What people look for on the page.
    var keywords: String {
        switch self {
        case .general: "appearance theme dark light notifications badge login default"
        case .accounts: "mailbox sign out remove add"
        case .reading: "images density mark read reply"
        case .composing: "signature send undo delay alias from snooze later schedule reminder morning"
        case .smartInbox: "vip important priority split tabs screener block senders notifications"
        case .calendar: "week reminders events"
        case .shortcuts: "keys keyboard hotkeys"
        }
    }
}

extension KeyboardShortcut {
    /// As menus write it: "⇧⌘N".
    var text: String {
        let marks: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return marks.filter { modifiers.contains($0.0) }.map(\.1).joined() + String(key.character).uppercased()
    }
}

// MARK: - Menus

/// A menu item with a real key equivalent. Never disabled: the menu bar looks at the model again only when a menu is opened,
/// and until then a key would do nothing, as at launch, before there was a mailbox. What to do is decided when the key is
/// pressed.
struct CommandButton: View {
    let model: AppModel
    let command: AppCommand

    init(_ id: String, model: AppModel) {
        self.model = model
        command = CommandRegistry.command(id)
    }

    var body: some View {
        Button(CommandContext(model).map(command.title) ?? command.title) { command.perform(in: model) }
            .keyboardShortcut(command.shortcut)
    }
}

/// "Message" in the menu bar: what can be done with the selection or the open conversation. Most keys are plain letters that
/// the window handles itself (`MailSession.handleKey`). As key equivalents of the menu they would also take the letters away
/// from text being typed, so the menu only shows them.
struct MessageMenuItems: View {
    let model: AppModel

    private struct Group: Identifiable {
        var id: Int
        var commands: [AppCommand]
    }

    var body: some View {
        // In the calendar no message is on the screen.
        let context = CommandContext(model).flatMap { $0.isMail ? $0 : nil }
        ForEach(groups(context)) { group in
            if group.id > 0 { Divider() }
            ForEach(group.commands) { item($0, context) }
        }
    }

    private func groups(_ context: CommandContext?) -> [Group] {
        let shown = CommandRegistry.all.filter { command in command.menu != nil && context.map(command.isShown) ?? true }
        return Dictionary(grouping: shown) { $0.menu ?? 0 }.map { Group(id: $0.key, commands: $0.value) }.sorted { $0.id < $1.id }
    }

    @ViewBuilder
    private func item(_ command: AppCommand, _ context: CommandContext?) -> some View {
        if command.shortcut != nil {
            CommandButton(command.id, model: model)
        } else {
            Button(context.map(command.title) ?? command.title) {
                model.showMainWindow()
                command.perform(in: model)
            }
            .badge(command.keys(model.preferences.value).first.map { Text($0) })
            .disabled(!(context.map(command.isEnabled) ?? false))
        }
    }
}
