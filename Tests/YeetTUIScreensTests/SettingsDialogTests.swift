import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct SettingsDialogTests {
    private func snapshot(model: String?, keyAvailable: Bool) -> SettingsDialog.Snapshot {
        SettingsDialog.Snapshot(
            appearance: "auto", themeDark: "yeet", themeLight: "adwaita", reasoning: nil, openAIFlex: true,
            openAIKeyAvailable: keyAvailable, model: model, contextLengthOverride: nil)
    }

    /// Moves the highlight to the control with `id`, bounded by the control count.
    private func select(_ id: String, in dialog: inout SettingsDialog) {
        for _ in 0..<dialog.controls.count where dialog.selectedID != id {
            _ = dialog.handle(.down)
        }
    }

    /// Model, Reasoning, Authentication and Custom providers open their own dialogs, as the Rust rows do.
    @Test func navigationRowsOpenTheirDialogs() {
        var dialog = SettingsDialog(snapshot: snapshot(model: "anthropic/claude-opus-4-7", keyAvailable: false))
        select("model", in: &dialog)
        #expect(dialog.handle(.enter) == .openModels)
        select("reasoning", in: &dialog)
        #expect(dialog.handle(.enter) == .openReasoning)
        select("auth", in: &dialog)
        #expect(dialog.handle(.enter) == .openAuthentication)
        select("providers", in: &dialog)
        #expect(dialog.handle(.enter) == .openCustomProviders)
    }

    /// OpenAI Flex needs an OpenAI model and an OpenAI key, and stays off the list of changes otherwise.
    @Test func openAIFlexNeedsOpenAIModelAndKey() {
        var missingKey = SettingsDialog(snapshot: snapshot(model: "openai/gpt-5.4", keyAvailable: false))
        select("openai_flex", in: &missingKey)
        #expect(missingKey.handle(.enter) == .keep)

        var otherModel = SettingsDialog(snapshot: snapshot(model: "anthropic/claude-opus-4-7", keyAvailable: true))
        select("openai_flex", in: &otherModel)
        #expect(otherModel.handle(.enter) == .keep)

        var ready = SettingsDialog(snapshot: snapshot(model: "openai/gpt-5.4", keyAvailable: true))
        select("openai_flex", in: &ready)
        #expect(ready.handle(.enter) == .apply(.openAIFlex(false)))
    }

    /// At 60 columns the highlighted control's detail is wider than its row, so it wraps on the status rows and is not cut.
    @Test func highlightedDetailWrapsOnTheStatusRowsAtSixtyColumns() {
        var dialog = SettingsDialog(snapshot: snapshot(model: "fake/m", keyAvailable: false))
        select("context_length", in: &dialog)
        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas)
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        let first = rows.firstIndex { $0.contains("Current-model override") }
        #expect(first != nil)
        #expect(first.map { rows[$0 + 1].contains("default") } == true)
        #expect(rows.contains { $0.contains("…") } == false)
    }

    /// The box is only as tall as its rows (16 list rows, one status row and the frame) at 100x40, so it does not open
    /// a box of empty rows over the conversation.
    @Test func boxIsAsTallAsItsRowsAtOneHundredColumns() {
        let dialog = SettingsDialog(snapshot: snapshot(model: "fake/m", keyAvailable: false))
        var canvas = ScreenCanvas(width: 100, height: 40)
        dialog.draw(into: &canvas)
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        let top = rows.firstIndex { $0.contains("╭") }
        let bottom = rows.firstIndex { $0.contains("╰") }
        #expect(top != nil && bottom != nil)
        #expect(bottom.flatMap { b in top.map { b - $0 + 1 } } == 19)
        #expect(rows.contains { $0.contains("Manage capabilities") })
    }

    /// At 60x20 the Advanced rows are below the fold: the list shows ▼ until it is scrolled to the end, then ▲ above.
    @Test func longListAtSixtyColumnsScrollsWithACue() {
        var dialog = SettingsDialog(snapshot: snapshot(model: "fake/m", keyAvailable: false))
        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas)
        var text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("▼") && !text.contains("▲"))
        #expect(!text.contains("Manage capabilities"))

        select("capabilities", in: &dialog)
        canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas)
        text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("Manage capabilities"))
        #expect(text.contains("▲") && !text.contains("▼"))
    }
}
