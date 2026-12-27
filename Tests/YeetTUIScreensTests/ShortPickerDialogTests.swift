import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct ShortPickerDialogTests {
    private func rows(_ width: Int, _ height: Int, _ draw: (inout ScreenCanvas) -> Void) -> [String] {
        var canvas = ScreenCanvas(width: width, height: height)
        draw(&canvas)
        return (0..<height).map { canvas.text(row: $0) }
    }

    private func frameHeight(_ rows: [String]) -> Int {
        rows.filter { $0.contains("│") || $0.contains("╭") || $0.contains("╰") }.count
    }

    /// The pickers are as tall as their rows, and at 60 columns every listed key is still whole.
    @Test func fitTheirRowsAndKeepKeysAtSixtyColumns() {
        let providers = (0..<10).map { AuthDialog.Row(provider: "provider\($0)", authenticated: false, method: "none") }
        for (width, height) in [(60, 20), (100, 40), (160, 45)] {
            let reasoning = rows(width, height) { ReasoningDialog(model: "fake/m", current: nil).draw(into: &$0) }
            #expect(frameHeight(reasoning) <= 12)
            #expect(reasoning.joined().contains("Esc close"))

            let capabilities = rows(width, height) { CapabilitiesDialog(disabled: []).draw(into: &$0) }
            #expect(frameHeight(capabilities) <= 17)
            #expect(capabilities.contains { $0.contains("Data Analysis") })
            #expect(capabilities.joined().contains("r refresh · Esc close"))

            let auth = rows(width, height) { AuthDialog(rows: providers).draw(into: &$0) }
            #expect(frameHeight(auth) <= 16)
            let footer = auth.first { $0.contains("╰") }?
                .replacingOccurrences(of: " · ", with: "·")
            #expect(footer?.contains("Enter/l sign in·k API key·x sign out·r refresh·Esc close") == true)
        }
    }

    /// A short window scrolls the providers so the highlighted one stays on screen.
    @Test func scrollsToTheHighlightedProvider() {
        var dialog = AuthDialog(rows: (0..<10).map {
            AuthDialog.Row(provider: "provider\($0)", authenticated: $0 == 9, method: "none")
        })
        let initial = rows(60, 12) { dialog.draw(into: &$0) }.joined()
        #expect(initial.contains("Authentication 1 of 10"))
        #expect(initial.contains("▸ ○ provider0"))
        for _ in 0..<9 { _ = dialog.handle(.down) }
        let shown = rows(60, 12) { dialog.draw(into: &$0) }.joined()
        #expect(shown.contains("▸ ● provider9"))
        #expect(shown.filter { $0 == "▸" }.count == 1)
        #expect(shown.contains("Authentication 10 of 10"))
    }

    /// At 60 columns the highlighted capability's description reads in full under the list.
    @Test func showsTheHighlightedDetailInFull() {
        var dialog = CapabilitiesDialog(disabled: [])
        for _ in 0..<7 { _ = dialog.handle(.down) }
        let shown = rows(60, 20) { dialog.draw(into: &$0) }
        #expect(shown.contains { $0.contains("extract PDF, DOCX, and sheet text") })
    }
}
