import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct InfoDialogTests {
    /// The arrows scroll within the lines and stay inside them, and Esc closes.
    @Test func scrollStaysInsideTheLinesAndEscapeCloses() {
        var dialog = InfoDialog(title: "Status", lines: ["a", "b", "c"])
        #expect(dialog.handle(.up) == .keep)
        #expect(dialog.offset == 0)
        dialog.handle(.pageDown)
        #expect(dialog.offset == 2)
        dialog.handle(.down)
        #expect(dialog.offset == 2)
        #expect(dialog.handle(.escape) == .close)
    }
}
