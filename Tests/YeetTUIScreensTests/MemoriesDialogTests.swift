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
}
