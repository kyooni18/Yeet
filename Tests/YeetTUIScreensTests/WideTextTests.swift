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

    /// The caret sits after two syllables in four columns, and a narrow row keeps only the syllable before the caret.
    @Test func composerCaretCountsColumns() {
        var draft = ComposerDraft()
        for character in "안녕" {
            draft.insert(character)
        }
        // The marker takes three columns, and the two syllables take four more.
        #expect(ComposerRow.caretColumn(draft: draft, width: 10) == 7)
        #expect(ComposerRow.caretColumn(draft: draft, width: 6) == 5)
        #expect(ComposerRow.lines(draft: draft, notice: nil, width: 6)[1].text == "+  녕")
    }
}
