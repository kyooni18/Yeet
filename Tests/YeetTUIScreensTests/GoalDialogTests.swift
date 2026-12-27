import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct GoalDialogTests {
    /// At narrow and wide sizes each mode's description and the intro read whole, the current mode is marked, and the keys fit.
    @Test func wrapsEveryDescriptionAndMarksTheCurrentMode() {
        for (width, height) in [(60, 20), (100, 40), (160, 45)] {
            var canvas = ScreenCanvas(width: width, height: height)
            GoalDialog(current: .on).draw(into: &canvas)
            let rows = (0..<canvas.height).map { canvas.text(row: $0) }
            let shown = rows.joined(separator: "\n")
            #expect(rows.contains { $0.contains("▸ ● ON") })
            #expect(rows.contains { $0.contains("tool results.") })
            #expect(rows.contains { $0.contains("blocker.") })
            #expect(rows.contains { $0.contains("going.") })
            #expect(shown.contains("Esc close"))
            #expect(shown.contains("Enter apply"))
            #expect(!shown.contains("…"))
        }
    }

    /// The arrows move the highlight and Enter applies the highlighted mode, not the current one.
    @Test func enterAppliesTheHighlightedMode() {
        var dialog = GoalDialog(current: .off)
        #expect(dialog.handle(.down) == .keep)
        #expect(dialog.handle(.enter) == .apply(.on))
        #expect(dialog.handle(.escape) == .close)
    }
}
