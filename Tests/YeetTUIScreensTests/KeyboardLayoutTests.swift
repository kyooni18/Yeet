import Testing
import TesseraTerminal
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
