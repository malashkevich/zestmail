import Observation
import SwiftUI
import ZestCore

/// What happens in a recipient field: the text being typed, the suggestions for it, the chosen chips. The addresses themselves are
/// the caller's.
@Observable @MainActor
final class RecipientEntry {
    private(set) var text = ""
    private(set) var options: [EmailAddress] = []
    /// The suggestion ⏎ takes.
    private(set) var highlighted: Int?
    /// Chips the next ⌫ removes.
    private(set) var selected: Set<Int> = []

    @ObservationIgnored var addresses: Binding<[EmailAddress]> = .constant([])
    @ObservationIgnored var suggest: @MainActor (String) -> [EmailAddress] = { _ in [] }
    /// Puts the cursor into the field.
    @ObservationIgnored var focus: () -> Void = {}

    // MARK: - Typing

    func type(_ new: String) {
        selected = []
        text = new
        if Self.isFinished(new) { return commit() }
        options = suggest(new).filter { !contains($0) }
        // A whole address may be a new one that only resembles a known one: then ⏎ takes what was typed.
        highlighted = options.isEmpty || EmailAddress(parsing: new).isValid ? nil : 0
    }

    /// There is a separator that is not part of a name: the address before it is ready.
    private static func isFinished(_ text: String) -> Bool {
        guard text.contains(where: { ",;".contains($0) || $0.isNewline }) else { return false }
        // The mark after the last separator is there only if the list was divided by it.
        let marked = EmailAddress.parseList(text + "\u{1}")
        return marked.last?.email == "\u{1}" || marked.count > 1
    }

    /// What was typed becomes chips.
    func commit() {
        let new = EmailAddress.parseList(text).map(resolved)
        text = ""
        dismissOptions()
        add(new)
    }

    /// Only a name was typed: the person, if there is just one.
    private func resolved(_ address: EmailAddress) -> EmailAddress {
        guard !address.isValid else { return address }
        let found = suggest(address.email)
        return found.count == 1 ? found[0] : address
    }

    func accept(_ option: EmailAddress) {
        text = ""
        dismissOptions()
        add([option])
    }

    private func add(_ new: [EmailAddress]) {
        var all = addresses.wrappedValue, known = Set(all.map(Self.key))
        for address in new where known.insert(Self.key(address)).inserted { all.append(address) }
        if all != addresses.wrappedValue { addresses.wrappedValue = all }
    }

    private func contains(_ address: EmailAddress) -> Bool { addresses.wrappedValue.contains { Self.key($0) == Self.key(address) } }
    private static func key(_ address: EmailAddress) -> String { address.email.lowercased() }

    // MARK: - Keys. Each says whether the key was for it.

    func enter() -> Bool {
        if let highlighted, options.indices.contains(highlighted) { accept(options[highlighted]) }
        else if !text.isEmpty { commit() }
        else { return false }
        return true
    }

    func moveHighlight(_ step: Int) -> Bool {
        guard !options.isEmpty else { return false }
        highlighted = highlighted.map { min(max($0 + step, 0), options.count - 1) } ?? (step > 0 ? 0 : options.count - 1)
        return true
    }

    func highlight(_ index: Int) { highlighted = index }

    func escape() -> Bool {
        guard !options.isEmpty || !selected.isEmpty else { return false }
        dismissOptions()
        selected = []
        return true
    }

    /// The first ⌫ chooses the last chip, the second removes it.
    func deleteBackward() -> Bool {
        guard text.isEmpty else { return false }
        if selected.isEmpty { selected = Set(addresses.wrappedValue.indices.suffix(1)) } else { removeSelected() }
        return true
    }

    /// ← and → walk along the chips while nothing is typed.
    func moveSelection(_ step: Int) -> Bool {
        let count = addresses.wrappedValue.count
        guard text.isEmpty, count > 0, !selected.isEmpty || step < 0 else { return false }
        let next = (step < 0 ? selected.min() ?? count : selected.max() ?? count) + step
        selected = next < count ? [max(next, 0)] : []
        return true
    }

    func selectAll() -> Bool {
        guard text.isEmpty, !addresses.wrappedValue.isEmpty else { return false }
        selected = Set(addresses.wrappedValue.indices)
        return true
    }

    // MARK: - Chips

    func select(_ index: Int) {
        focus()
        selected = [index]
    }

    func remove(_ index: Int) {
        selected = [index]
        removeSelected()
    }

    func removeSelected() {
        let gone = selected
        selected = []
        addresses.wrappedValue = addresses.wrappedValue.enumerated().filter { !gone.contains($0.offset) }.map(\.element)
    }

    /// Back to text.
    func edit(_ index: Int) {
        focus()
        commit()
        guard addresses.wrappedValue.indices.contains(index) else { return }
        let address = addresses.wrappedValue[index]
        remove(index)
        text = MailFormat.fullAddress(address)
    }

    /// The chosen chips as text; nil: none are chosen.
    var selectedText: String? {
        let chosen = addresses.wrappedValue.enumerated().filter { selected.contains($0.offset) }.map { MailFormat.fullAddress($0.element) }
        return chosen.isEmpty ? nil : chosen.joined(separator: ", ")
    }

    // MARK: - Leaving

    /// The cursor has left the field: an unfinished address becomes a chip.
    func end() {
        selected = []
        if text.isEmpty { dismissOptions() } else { commit() }
    }

    func dismissOptions() {
        options = []
        highlighted = nil
    }
}
