import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct MemoriesDialogTests {
    /// `d` asks first, Enter deletes the highlighted memory at its revision, and Esc cancels a pending delete before it closes.
    @Test func deleteNeedsAConfirmation() {
        let items = [MemoriesDialog.Item(id: "m1", revision: 3, kind: "explicit", privacy: "shared", text: "Prefers tabs")]
        var dialog = MemoriesDialog(items: items)
        #expect(dialog.handle(.character("d")) == .keep)
        #expect(dialog.handle(.enter) == .delete(id: "m1", revision: 3))
        #expect(dialog.handle(.character("d")) == .keep)
        #expect(dialog.handle(.escape) == .keep)
        #expect(!dialog.confirmingDelete)
        #expect(dialog.handle(.escape) == .close)
    }

    /// A list longer than its box scrolls, so the highlighted memory is on screen rather than below the frame.
    @Test func longListScrollsToTheHighlightedMemory() {
        let items = (1...30).map {
            MemoriesDialog.Item(id: "m\($0)", revision: 1, kind: "explicit", privacy: "shared", text: "Memory number \($0)")
        }
        var dialog = MemoriesDialog(items: items)
        for _ in 0..<29 { _ = dialog.handle(.down) }
        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas)
        let text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("Memory number 30"))
    }
}
