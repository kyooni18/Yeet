import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct ModelPickerDialogTests {
    /// The saved default is highlighted when it is cached, Enter chooses the highlighted model, and an empty cache chooses nothing.
    @Test func currentModelIsHighlightedAndEnterChoosesIt() {
        let items = [
            ModelPickerDialog.Item(id: "openai/gpt-5.4", contextLength: nil),
            ModelPickerDialog.Item(id: "anthropic/claude-opus-4-7", contextLength: 200_000),
        ]
        var dialog = ModelPickerDialog(items: items, current: "anthropic/claude-opus-4-7")
        #expect(dialog.selected == 1)
        #expect(dialog.handle(.enter) == .choose("anthropic/claude-opus-4-7"))
        #expect(dialog.handle(.up) == .keep)
        #expect(dialog.handle(.enter) == .choose("openai/gpt-5.4"))
        #expect(dialog.handle(.escape) == .close)

        var empty = ModelPickerDialog(items: [], current: nil)
        #expect(empty.handle(.enter) == .keep)
    }

    @Test func filtersAsYouTypeAndKeepsTheHighlightVisible() {
        let items = (0..<24).map { ModelPickerDialog.Item(id: "local/KJ-model-\($0)", contextLength: nil) }
        var dialog = ModelPickerDialog(items: items, current: items.last?.id)
        var canvas = ScreenCanvas(width: 80, height: 14)
        dialog.draw(into: &canvas)
        #expect((0..<14).contains { canvas.text(row: $0).contains("▸ local/KJ-model-23") })
        for character in "kj 2" { _ = dialog.handle(.character(character)) }
        #expect(dialog.matches.map(\.id) == [2, 12, 20, 21, 22, 23].map { items[$0].id })
        _ = dialog.handle(.down)
        #expect(dialog.handle(.enter) == .choose(items[12].id))
        _ = dialog.handle(.clearLine)
        #expect(dialog.matches == items)
    }

}
