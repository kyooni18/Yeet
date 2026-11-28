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
}
