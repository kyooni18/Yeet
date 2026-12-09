import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct StatusDialogTests {
    /// `r` asks for a refresh, and a refresh with fewer rows pulls the scroll back inside the body.
    @Test func refreshKeepsScrollInsideTheBody() {
        let long = [StatusDialog.Section("Usage", (0..<10).map { StatusDialog.Row("k\($0)", "v") })]
        var dialog = StatusDialog(sections: long)
        dialog.handle(.end)
        #expect(dialog.offset == 10)
        #expect(dialog.handle(.character("r")) == .refresh)
        dialog.update([StatusDialog.Section("Usage", [StatusDialog.Row("k", "v")])])
        #expect(dialog.offset == 1)
        #expect(dialog.handle(.escape) == .close)
    }
}
