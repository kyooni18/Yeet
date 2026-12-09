import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct SectionDialogTests {
    /// `r` asks for a refresh, and a refresh with fewer rows pulls the scroll back inside the body.
    @Test func refreshKeepsScrollInsideTheBody() {
        let long = [SectionDialog.Section("Usage", (0..<10).map { SectionDialog.Row("k\($0)", "v") })]
        var dialog = SectionDialog(title: "Status", sections: long)
        dialog.handle(.end)
        #expect(dialog.offset == 10)
        #expect(dialog.handle(.character("r")) == .refresh)
        dialog.update([SectionDialog.Section("Usage", [SectionDialog.Row("k", "v")])])
        #expect(dialog.offset == 1)
        #expect(dialog.handle(.escape) == .close)
    }
}
