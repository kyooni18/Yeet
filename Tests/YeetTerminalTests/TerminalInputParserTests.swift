import Testing
@testable import YeetTerminal

@Suite struct TerminalInputParserTests {
    private func events(_ chunks: String..., flush: Bool = false) -> [TerminalEvent] {
        var parser = TerminalInputParser()
        var out = chunks.flatMap { parser.feed(Array($0.utf8)) }
        if flush { out += parser.flush() }
        return out
    }

    @Test func legacyKeysAndText() {
        #expect(events("a\u{3}\r\u{7F}é") == [
            .key(KeyEvent(.char("a"))), .key(KeyEvent(.char("c"), .ctrl)), .key(KeyEvent(.enter)),
            .key(KeyEvent(.backspace)), .key(KeyEvent(.char("é"))),
        ])
    }

    @Test func escapeIsHeldUntilFlushedAndAltPrefixes() {
        #expect(events("\u{1B}").isEmpty)
        #expect(events("\u{1B}", flush: true) == [.key(KeyEvent(.escape))])
        #expect(events("\u{1B}b") == [.key(KeyEvent(.char("b"), .alt))])
        // `Esc [` alone is Alt+[ once nothing follows.
        #expect(events("\u{1B}[", flush: true) == [.key(KeyEvent(.char("["), .alt))])
    }

    @Test func csiKeysWithModifiersAndKitty() {
        #expect(events("\u{1B}[1;5C\u{1B}[6;2~\u{1B}[Z\u{1B}OA") == [
            .key(KeyEvent(.right, .ctrl)), .key(KeyEvent(.pageDown, .shift)), .key(KeyEvent(.tab, .shift)), .key(KeyEvent(.up)),
        ])
        #expect(events("\u{1B}[13;2u\u{1B}[27u\u{1B}[93;3u\u{1B}[99;5:3u") == [
            .key(KeyEvent(.enter, .shift)), .key(KeyEvent(.escape)), .key(KeyEvent(.char("]"), .alt)),
        ])
    }

    @Test func sequencesSplitAcrossReads() {
        #expect(events("\u{1B}[1;", "5A") == [.key(KeyEvent(.up, .ctrl))])
        var parser = TerminalInputParser()
        #expect(parser.feed([0xE2, 0x82]).isEmpty)
        #expect(parser.feed([0xAC]) == [.key(KeyEvent(.char("€")))])
    }

    @Test func mousePasteFocusAndBackground() {
        #expect(events("\u{1B}[<0;10;5M\u{1B}[<32;11;5M\u{1B}[<0;11;5m\u{1B}[<65;1;1M") == [
            .mouse(MouseEvent(button: .left, kind: .press, row: 4, column: 9)),
            .mouse(MouseEvent(button: .left, kind: .drag, row: 4, column: 10)),
            .mouse(MouseEvent(button: .left, kind: .release, row: 4, column: 10)),
            .mouse(MouseEvent(button: .wheelDown, kind: .press, row: 0, column: 0)),
        ])
        #expect(events("\u{1B}[200~line\r\u{1B}[A", "two\u{1B}[20", "1~x") == [.paste("line\n\u{1B}[Atwo"), .key(KeyEvent(.char("x")))])
        #expect(events("\u{1B}[I\u{1B}[O") == [.focus(true), .focus(false)])
        #expect(events("\u{1B}]11;rgb:ffff/8080/0000\u{1B}\\") == [.background(RGB(255, 128, 0))])
    }
}
