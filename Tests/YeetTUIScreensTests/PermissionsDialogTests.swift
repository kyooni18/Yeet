import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct PermissionsDialogTests {
    /// The dialog opens on the preset in force, and each description reads in full at a narrow width instead of being cut.
    @Test func opensOnTheCurrentPresetAndWrapsEveryDescription() {
        let dialog = PermissionsDialog(policy: .unlimited)
        #expect(dialog.selected == .unlimited)

        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas)
        let text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("▸ Unlimited"))
        #expect(text.contains("disabled"))
        #expect(text.contains("automatically"))
        #expect(!text.contains("…"))
        #expect(text.contains("Esc close"))
    }

    /// The frame is opaque: a code block or table under the dialog must not show through its cells.
    @Test func theFrameCoversWhatIsBehindIt() {
        var canvas = ScreenCanvas(width: 100, height: 40)
        for row in 0..<canvas.height {
            canvas.fill(row: row, column: 0, width: canvas.width, style: ScreenLine.Style(on: .code))
        }
        PermissionsDialog(policy: .unlimited).draw(into: &canvas)
        let spans = (0..<canvas.height).flatMap { row in canvas.spans(row: row).map { (row, $0) } }
        let current = spans.first { $0.1.text.contains("Current:") }
        #expect(current?.1.style.background == ScreenLine.Style(on: .background).background)
    }
}
