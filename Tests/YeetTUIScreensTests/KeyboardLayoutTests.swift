import Testing
import TesseraTerminal
@testable import YeetCore
@testable import YeetTUIScreens

/// With the Korean input source on, a kitty-protocol terminal sends Ctrl+C as Ctrl+ㅊ, which was dropped.
@Test func shortcutsTypedInKoreanReadAsTheirKeys() {
    var parser = TerminalInputParser()
    #expect(parser.feed(Array("\u{1B}[12618;5u".utf8)) == [.key(KeyEvent(.char("ㅊ"), .ctrl))])
    #expect(KeyboardLayout.shortcut(KeyEvent(.char("ㅊ"), .ctrl)) == KeyEvent(.char("c"), .ctrl))
    #expect(KeyboardLayout.shortcut(KeyEvent(.char("ㅔ"), .ctrl)) == KeyEvent(.char("p"), .ctrl))
    #expect(KeyboardLayout.shortcut(KeyEvent(.char("ㅠ"), .alt)) == KeyEvent(.char("b"), .alt))
    // Typed text stays Korean.
    #expect(KeyboardLayout.shortcut(KeyEvent(.char("ㅊ"))) == KeyEvent(.char("ㅊ")))
}

/// With the Korean input source on, the keys under y, a and n type jamo. The prompts answer them; a syllable answers nothing.
@Test func promptsAnswerTheKoreanKeys() {
    let approval = PermissionPromptDialog(request: PermissionRequest(
        id: "1", kind: "shell", target: "ls", operation: "shell", reason: "test"))
    #expect(approval.handle(.character("ㅛ")) == .once)
    #expect(approval.handle(.character("ㅁ")) == .session)
    #expect(approval.handle(.character("ㅜ")) == .deny)
    #expect(approval.handle(.character("요")) == nil)
    #expect(approval.handle(.enter) == nil)
    #expect(StopConfirmDialog().handle(.character("ㅛ")) == .stop)
    #expect(StopConfirmDialog().handle(.character("ㅜ")) == .keep)
}
