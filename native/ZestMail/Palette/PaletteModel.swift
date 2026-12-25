import AppKit
import Foundation
import Observation
import ZestCore
import ZestSearch

/// The command palette: what is typed, what was found, and which line Return runs.
@Observable @MainActor
final class PaletteModel {
    struct Item: Identifiable {
        let id: String
        var title: String
        var detail: String?
        var icon: String
        var keys: [String] = []
        var isEnabled = true
        /// Worth offering again: not a search or a person, which mean something only with the text typed for them.
        var isRemembered = false
        let run: (AppModel) -> Void
    }

    struct Section: Identifiable {
        let title: String
        var items: [Item]
        var id: String { title }
    }

    private(set) var isOpen = false
    /// Which opening this is. A palette opened again while the last one fades is a new one, with the keyboard in its field.
    private(set) var opening = 0
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            update()
        }
    }
    private(set) var sections: [Section] = []
    private(set) var highlightedID: String?
    /// Grows with every move of the highlight by a key: only then the list scrolls to it.
    private(set) var keyMoves = 0

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let settings: UserDefaults
    /// Where the pointer was when the lines last moved: a line that comes under a still pointer is not pointed at.
    @ObservationIgnored private var pointer: NSPoint = .zero

    private static let recentsKey = "palette.recent"
    private static let recentsLimit = 20
    /// How many recent commands are shown, results found, and people offered.
    private static let shownRecents = 5, shownResults = 30, shownPeople = 3
    /// A person is a better answer than a loose match and a worse one than the beginning of a command.
    private static let personScore = 78.0
    private static let recentBonus = 3.0

    init(settings: UserDefaults) { self.settings = settings }

    /// Ids of the commands run from here, the latest first.
    private var recents: [String] { settings.stringArray(forKey: Self.recentsKey) ?? [] }

    func attach(_ model: AppModel) { self.model = model }

    // MARK: - Opening

    func toggle() {
        if isOpen { return close() }
        guard let model, model.session != nil, !model.isAddingAccount else { return }
        model.showMainWindow()
        isOpen = true
        opening += 1
        query = ""
        update()
    }

    /// The keys go back to where they were most useful: the list.
    func close() {
        guard isOpen else { return }
        // What it shows stays for its fade. Opening it starts anew.
        isOpen = false
        if model?.section == .mail { model?.session?.focus(.list) }
    }

    // MARK: - Choosing

    private var items: [Item] { sections.flatMap(\.items) }

    /// Dimmed lines are passed over.
    func moveHighlight(_ offset: Int) {
        let usable = items.filter(\.isEnabled)
        guard !usable.isEmpty else { return }
        pointer = NSEvent.mouseLocation
        let index = usable.firstIndex { $0.id == highlightedID }
        highlightedID = usable[index.map { min(max($0 + offset, 0), usable.count - 1) } ?? 0].id
        keyMoves += 1
    }

    func pointerEntered(_ item: Item) {
        guard item.isEnabled, NSEvent.mouseLocation != pointer else { return }
        pointer = NSEvent.mouseLocation
        highlightedID = item.id
    }

    func submit() {
        if let item = items.first(where: { $0.id == highlightedID }) { choose(item) }
    }

    func choose(_ item: Item) {
        guard isOpen, item.isEnabled, let model else { return }
        if item.isRemembered { settings.set(Array(([item.id] + recents.filter { $0 != item.id }).prefix(Self.recentsLimit)), forKey: Self.recentsKey) }
        // Closed first: the command may open something in its place or want the keyboard.
        close()
        item.run(model)
    }

    // MARK: - Finding

    private func update() {
        guard isOpen, let model, let context = CommandContext(model) else { return }
        pointer = NSEvent.mouseLocation
        let commands = (CommandRegistry.all + CommandRegistry.providers.flatMap { $0(context) })
            .filter { $0.id != "app.palette" && $0.isShown(context) }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        sections = text.isEmpty ? overview(commands, context) : found(text, commands, context)
        highlightedID = items.first(where: \.isEnabled)?.id
    }

    private func item(_ command: AppCommand, _ context: CommandContext) -> Item {
        Item(id: command.id, title: command.title(context), icon: command.icon, keys: command.keys(context.model.preferences.value),
             isEnabled: command.isEnabled(context), isRemembered: true) { command.perform(in: $0) }
    }

    /// Nothing is typed: the recent commands, then everything that can be done now.
    private func overview(_ commands: [AppCommand], _ context: CommandContext) -> [Section] {
        let usable = commands.filter { $0.isEnabled(context) }
        let recent = recents.compactMap { id in usable.first { $0.id == id } }.prefix(Self.shownRecents)
        let rest = usable.filter { command in !recent.contains { $0.id == command.id } }
        return ([Section(title: "Recent", items: recent.map { item($0, context) })]
            + AppCommand.Section.allCases.map { section in Section(title: section.rawValue, items: rest.filter { $0.section == section }.map { item($0, context) }) })
            .filter { !$0.items.isEmpty }
    }

    /// The section with the best answer comes first, so Return runs the best answer.
    private func found(_ text: String, _ commands: [AppCommand], _ context: CommandContext) -> [Section] {
        let query = CommandQuery(text), recents = Set(recents.prefix(Self.shownRecents))
        var ranked: [(section: String, item: Item, score: Double)] = commands.compactMap { command in
            guard let score = query.score(CommandText(title: command.title(context), keywords: command.keywords)) else { return nil }
            let item = item(command, context)
            // What cannot be done now is still found, below everything that can.
            return (command.section.rawValue, item, score + (recents.contains(command.id) ? Self.recentBonus : 0) - (item.isEnabled ? 0 : 1000))
        }
        ranked = Array(ranked.enumerated().sorted { ($0.element.score, $1.offset) > ($1.element.score, $0.offset) }.map(\.element).prefix(Self.shownResults))
        var sections: [Section] = []
        func add(_ item: Item, to title: String) {
            if let index = sections.firstIndex(where: { $0.title == title }) { sections[index].items.append(item) } else { sections.append(.init(title: title, items: [item])) }
        }
        let people = people(text, context)
        let better = ranked.prefix { $0.score > Self.personScore }
        for entry in better { add(entry.item, to: entry.section) }
        for item in people { add(item, to: "People") }
        for entry in ranked.dropFirst(better.count) { add(entry.item, to: entry.section) }
        add(Item(id: "search", title: "Search for “\(text)”", detail: "All Mail", icon: "magnifyingglass") { model in
            model.section = .mail
            model.session?.searchAllMail(text)
        }, to: "Search")
        return sections
    }

    /// Write to a person, or see their mail. An address does not have to be known.
    private func people(_ text: String, _ context: CommandContext) -> [Item] {
        var people = Array(context.session.directory.suggest(text).prefix(Self.shownPeople))
        if let address = CommandQuery.address(in: text), !people.contains(where: { $0.email.lowercased() == address.lowercased() }) {
            people.insert(EmailAddress(email: address), at: 0)
        }
        return people.flatMap { person in
            let detail = person.displayName == person.email ? nil : person.email
            return [
                Item(id: "write.\(person.email)", title: "New Message to \(person.displayName)", detail: detail, icon: "square.and.pencil") { $0.session?.compose(to: person) },
                Item(id: "from.\(person.email)", title: "Search Mail from \(person.displayName)", detail: detail, icon: "person.crop.circle") { model in
                    model.section = .mail
                    model.session?.searchMail(from: person)
                },
            ]
        }
    }
}

extension MailSession {
    func searchAllMail(_ text: String) {
        search.clear()
        search.query = text
        search.remember()
        focus(.list)
    }

    func searchMail(from person: EmailAddress) {
        search.clear()
        search.choose(PersonSuggestion(person: person, rest: ""))
        search.setRole(.from)
        focus(.list)
    }
}
