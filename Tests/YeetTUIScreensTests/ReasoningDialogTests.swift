import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct ReasoningDialogTests {
    /// Standard models offer four choices; the extended families add xhigh and max, as Rust's `reasoning_levels_for_model`.
    @Test func choicesFollowTheModelFamily() {
        #expect(ReasoningPolicy.choices(for: "anthropic/claude-sonnet-4-5") == ["auto", "low", "medium", "high"])
        #expect(ReasoningPolicy.choices(for: "anthropic/claude-opus-4-7") == ["auto", "low", "medium", "high", "xhigh", "max"])
        #expect(ReasoningPolicy.choices(for: "openai/gpt-5.6") == ["auto", "low", "medium", "high", "xhigh", "max"])
        #expect(ReasoningPolicy.choices(for: "openai/gpt-5.4") == ["auto", "low", "medium", "high"])
    }

    /// Enter applies the highlighted choice, and `auto` applies as nil so the saved level is cleared.
    @Test func enterAppliesTheHighlightedChoice() {
        var dialog = ReasoningDialog(model: "openai/gpt-5.4", current: "medium")
        #expect(dialog.choices[dialog.selected] == "medium")
        #expect(dialog.handle(.down) == .keep)
        #expect(dialog.handle(.enter) == .apply("high"))
        #expect(dialog.handle(.up) == .keep)
        #expect(dialog.handle(.up) == .keep)
        #expect(dialog.handle(.up) == .keep)
        #expect(dialog.handle(.enter) == .apply(nil))
        #expect(dialog.handle(.escape) == .close)
    }
}
