import Testing
@testable import ZestCore

@Suite struct ListSelectionTests {
    private let order = Array("abcdefgh")

    private func opened(_ id: Character) -> ListSelection<Character> {
        var selection = ListSelection<Character>()
        selection.reset(to: id)
        return selection
    }

    @Test func toggling() {
        var selection = opened("b")
        #expect(selection.isEmpty)
        selection.toggle("b")
        selection.toggle("d")
        #expect(selection.ids == ["b", "d"])
        selection.toggle("b")
        #expect(selection.ids == ["d"])
        #expect(selection.focus == "b")
        selection.toggle("d")
        #expect(selection.isEmpty)
    }

    @Test func rangeGrowsAndShrinksAroundItsAnchor() {
        var selection = opened("d")
        selection.extend(to: "f", in: order)
        #expect(selection.ids == ["d", "e", "f"])
        selection.extend(to: "b", in: order)
        #expect(selection.ids == ["b", "c", "d"])
        #expect(selection.anchor == "d")
        #expect(selection.focus == "b")
    }

    @Test func rangeKeepsWhatWasChosenApart() {
        var selection = opened("a")
        selection.toggle("a")
        selection.toggle("e")
        selection.extend(to: "g", in: order)
        #expect(selection.ids == ["a", "e", "f", "g"])
        selection.extend(to: "f", in: order)
        #expect(selection.ids == ["a", "e", "f"])
    }

    @Test func keyboardRange() {
        var selection = opened("c")
        selection.extend(by: 1, in: order)
        selection.extend(by: 1, in: order)
        #expect(selection.ids == ["c", "d", "e"])
        selection.extend(by: -1, in: order)
        #expect(selection.ids == ["c", "d"])
        selection.extend(by: -1, in: order)
        selection.extend(by: -1, in: order)
        #expect(selection.ids == ["b", "c"])
        for _ in 0..<10 { selection.extend(by: -1, in: order) }
        #expect(selection.ids == ["a", "b", "c"])
    }

    @Test func rangeWithoutAStart() {
        var selection = ListSelection<Character>()
        selection.extend(to: "c", in: order)
        #expect(selection.ids == ["c"])
        selection.reset()
        selection.extend(by: 1, in: order)
        #expect(selection.ids == ["a"])
        selection.reset()
        selection.extend(by: -1, in: order)
        #expect(selection.ids == ["h"])
        selection.extend(to: "z", in: order)
        #expect(selection.ids == ["h"])
        selection.reset()
        selection.extend(by: 1, in: [])
        #expect(selection.isEmpty)
    }

    @Test func focusMovesWithoutChanging() {
        var selection = opened("c")
        selection.toggle("c")
        selection.moveFocus(by: 2, in: order)
        #expect(selection.ids == ["c"])
        selection.toggle("e")
        #expect(selection.ids == ["c", "e"])
        selection.moveFocus(by: 100, in: order)
        #expect(selection.focus == "h")
        selection.clear()
        #expect(selection.isEmpty && selection.focus == "h")
    }

    @Test func everything() {
        var selection = opened("c")
        selection.select(order)
        #expect(selection.count == 8)
        selection.toggle("a")
        #expect(selection.count == 7)
        // A range after it keeps the rest.
        selection.extend(to: "b", in: order)
        #expect(selection.count == 8)
    }

    /// New mail on top, rows changing places: the same rows stay selected.
    @Test func survivesAnUpdate() {
        var selection = opened("b")
        selection.extend(to: "d", in: order)
        let new = Array("xydacbefgh")
        selection.listChanged(from: Set(order), to: Set(new))
        #expect(selection.ids == ["b", "c", "d"])
        selection.extend(by: 1, in: new)
        #expect(selection.anchor == "b")
        #expect(selection.focus == "a")
    }

    @Test func forgetsWhatHasLeft() {
        var selection = opened("b")
        selection.extend(to: "d", in: order)
        selection.listChanged(from: Set(order), to: Set("abdefgh"))
        #expect(selection.ids == ["b", "d"])
        selection.listChanged(from: Set("abdefgh"), to: Set("aefgh"))
        #expect(selection.isEmpty)
        #expect(selection.anchor == nil && selection.focus == nil)
        // It does not come back selected.
        selection.listChanged(from: Set("aefgh"), to: Set(order))
        #expect(selection.isEmpty)
    }

    @Test func keepsWhatWasNeverLoaded() {
        var selection = ListSelection<Character>()
        selection.select(Array("abcxyz"))
        selection.listChanged(from: Set("abc"), to: Set("ab"))
        #expect(selection.ids == Set("abxyz"))
        // Loaded by scrolling, then gone.
        selection.listChanged(from: Set("ab"), to: Set("abx"))
        selection.listChanged(from: Set("abx"), to: Set("ab"))
        #expect(selection.ids == Set("abyz"))
    }

    /// Two conversations turned out to be one.
    @Test func followsARenamedRow() {
        var selection = opened("b")
        selection.toggle("b")
        selection.toggle("c")
        selection.listChanged(from: Set("abc"), to: Set("ab")) { $0 == "c" ? "b" : nil }
        #expect(selection.ids == ["b"])
        #expect(selection.focus == "b")
    }
}
