import Testing
@testable import YeetTerminal

@Suite struct TerminalRendererTests {
    @Test func redrawsOnlyChangedCellsAndStripsControls() {
        var renderer = TerminalRenderer(colorDepth: .trueColor)
        var frame = TerminalFrame(columns: 4, rows: 2)
        _ = renderer.render(frame, cursor: nil)
        frame[1, 2] = TerminalCell("x", CellStyle(foreground: .rgb(RGB(1, 2, 3))))
        let out = renderer.render(frame, cursor: TerminalCursor(row: 0, column: 1))
        #expect(out == "\u{1B}[?2026h\u{1B}[?25l\u{1B}[2;3H\u{1B}[0;38;2;1;2;3mx\u{1B}[0m\u{1B}[1;2H\u{1B}[5 q\u{1B}[?25h\u{1B}[?2026l")
        // Nothing changed: no cells are drawn.
        #expect(renderer.render(frame, cursor: nil) == "\u{1B}[?2026h\u{1B}[?25l\u{1B}[?2026l")
        frame[0, 0] = TerminalCell("\u{1B}")
        #expect(renderer.render(frame, cursor: nil).contains("\u{FFFD}"))
    }

    @Test func downsamplesColors() {
        #expect(TerminalColor.rgb(RGB(255, 0, 0)).downsampled(to: .ansi256) == .indexed(196))
        #expect(TerminalColor.rgb(RGB(16, 16, 16)).downsampled(to: .ansi256) == .indexed(233))
        #expect(TerminalColor.rgb(RGB(250, 250, 250)).downsampled(to: .ansi16) == .indexed(15))
        #expect(TerminalColor.rgb(RGB(1, 2, 3)).downsampled(to: .none) == .default)
    }
}
