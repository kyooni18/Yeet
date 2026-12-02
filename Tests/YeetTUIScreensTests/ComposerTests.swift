import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct ComposerTests {
    /// Word edits, undo by word, and soft-wrap with the caret moving between wrapped rows.
    @Test func textBufferEditsUndoesAndWraps() {
        var buffer = TextBuffer()
        for character in "hello brave world" { buffer.insert(character) }
        buffer.deleteWordBackward()
        #expect(buffer.text == "hello brave ")
        buffer.undo()
        #expect(buffer.text == "hello brave world")
        buffer.undo()
        #expect(buffer.text == "hello brave")

        let lines = buffer.visualLines(width: 6)
        #expect(lines.map { buffer.text(of: $0) } == ["hello ", "brave"])
        let moved = buffer.moveVertically(by: -1, width: 6)
        #expect(moved)
        #expect(buffer.textBeforeCursor == "hello")
    }

    /// History on Up past the first row, a long paste folding into a chip that expands on send, and a continued line.
    @Test func composerHistoryPasteAndSubmit() {
        var composer = Composer(history: ["first", "second"])
        let up = composer.handle(.up, wrapWidth: 40)
        #expect(up == .handled)
        #expect(composer.text == "second")
        let down = composer.handle(.down, wrapWidth: 40)
        #expect(down == .handled)
        #expect(composer.text == "")

        _ = composer.handle(.paste("a\nb\nc\nd\ne"), wrapWidth: 40)
        #expect(composer.text == "[Pasted text #1 +5 lines]")
        _ = composer.handle(.character("\\"), wrapWidth: 40)
        _ = composer.handle(.enter, wrapWidth: 40)
        _ = composer.handle(.character("x"), wrapWidth: 40)
        let sent = composer.handle(.enter, wrapWidth: 40)
        #expect(sent == .submit("a\nb\nc\nd\ne\nx"))
    }
}
