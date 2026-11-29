import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct WideTextTests {
    /// Hangul takes two columns, so fitting and wrapping count columns and never split a syllable.
    @Test func wideCharactersCountTwoColumns() {
        #expect(ScreenText.fit("안녕하세요", 5) == "안녕…")
        #expect(ScreenText.fit("안녕하세요", 1) == "…")
        #expect(ScreenText.wrap("안녕 하세요", width: 4) == ["안녕", "하세", "요"])
    }

    /// The caret sits after two syllables, four columns past the text's start, so the column counts the syllables' width.
    @Test func composerCaretCountsColumns() {
        var draft = ComposerDraft()
        for character in "안녕" {
            draft.insert(character)
        }
        let layout = ComposerRow.layout(width: 40, anchor: ComposerRow.composerAnchor(width: 40))
        let caret = layout.textColumn + ComposerRow.field(draft: draft, columns: layout.room + ComposerRow.marker.count).caret
        #expect(caret == 9)
        var canvas = ScreenCanvas(width: 40, height: 1)
        ComposerRow.drawInput(into: &canvas, row: 0, width: 40, anchor: ComposerRow.composerAnchor(width: 40), draft: draft, placeholder: nil)
        #expect(canvas.text(row: 0).hasPrefix("  +  안녕"))
    }
}
