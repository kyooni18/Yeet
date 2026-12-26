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

    /// At 60 columns a long description wraps onto the rows below instead of being cut, and the close key stays in the hint.
    @Test func longDescriptionsWrapAtSixtyColumnsAndCloseStaysInTheHint() {
        let dialog = SectionDialog(title: "Keys", sections: [
            SectionDialog.Section("General", [SectionDialog.Row("Ctrl+D", "detach while a reply runs, else quit")]),
        ])
        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas)
        let text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("else quit"))
        #expect(text.contains("Esc close"))
    }
}
