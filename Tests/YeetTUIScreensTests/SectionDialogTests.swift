import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct SectionDialogTests {
    /// `r` asks for a refresh, and a refresh with fewer rows pulls the scroll back inside the body.
    @Test func refreshKeepsScrollInsideTheBody() {
        let long = [SectionDialog.Section("Usage", (0..<10).map { SectionDialog.Row("k\($0)", "v") })]
        var dialog = SectionDialog(title: "Status", sections: long)
        dialog.handle(.end)
        #expect(dialog.offset == 10)
        #expect(dialog.handle(.character("r")) == .refresh)
        dialog.update([SectionDialog.Section("Usage", [SectionDialog.Row("k", "v")])])
        #expect(dialog.offset == 1)
        #expect(dialog.handle(.escape) == .close)
    }

    private func drawnRows(_ dialog: SectionDialog, width: Int, height: Int) -> [String] {
        var canvas = ScreenCanvas(width: width, height: height)
        dialog.draw(into: &canvas)
        return (0..<height).map { canvas.text(row: $0) }
    }

    private func frame(_ rows: [String]) -> (top: Int, bottom: Int) {
        (
            rows.firstIndex { $0.contains("╭") } ?? -1,
            rows.firstIndex { $0.contains("╰") } ?? -1
        )
    }

    /// A short window is as tall as its wrapped rows need, with no blank row under the title and the last row directly
    /// above the bottom border. Counting only logical lines would miss a row whose value wraps at 60 columns.
    @Test func shortWindowsFitTheirWrappedRows() {
        let rows = (0..<6).map { SectionDialog.Row("k\($0)", "v\($0)") }
            + [SectionDialog.Row("Note", "alpha bravo charlie delta echo foxtrot golf hotel india juliett kilo")]
        let dialog = SectionDialog(
            title: "Custom providers", sections: [SectionDialog.Section("FAKE", rows)])
        let canvasRows = drawnRows(dialog, width: 60, height: 20)
        let frame = frame(canvasRows)
        // Heading, six short rows and one row wrapped onto two: nine physical rows inside the two borders.
        #expect(frame.bottom - frame.top + 1 == 11)
        #expect(canvasRows[frame.top + 1].contains("FAKE"))
        #expect(canvasRows[frame.bottom - 1].contains("kilo"))
        #expect(canvasRows[frame.bottom].contains("Esc close"))
    }

    /// Long content stays within the 80 percent cap and its heading counts the logical lines actually on screen at
    /// 60 columns, moving on as the owner scrolls.
    @Test func longWindowsCapAndCountAtSixtyColumns() {
        var dialog = SectionDialog(title: "Status", sections: [
            SectionDialog.Section("Usage", (0..<30).map { SectionDialog.Row("k\($0)", "v") }),
        ])
        var canvasRows = drawnRows(dialog, width: 60, height: 20)
        #expect(canvasRows.joined(separator: "\n").contains("1–14 of 31"))
        #expect(canvasRows.joined(separator: "\n").contains("r refresh · Esc close"))
        _ = dialog.handle(.down)
        _ = dialog.handle(.down)
        canvasRows = drawnRows(dialog, width: 60, height: 20)
        #expect(canvasRows.joined(separator: "\n").contains("3–16 of 31"))
    }

    /// A rebuild that changes a wrapped height (Status and Workspace rebuild every second) keeps the scroll position,
    /// and the box top and first shown line stay put instead of the whole box jumping.
    @Test func refreshKeepsTopAndScrollWhenWrappedHeightChanges() {
        func sections(longNote: Bool) -> [SectionDialog.Section] {
            var rows = (0..<6).map { SectionDialog.Row("k\($0)", "v\($0)") }
            if longNote {
                rows[0] = SectionDialog.Row("k0", String(repeating: "alpha bravo charlie delta ", count: 9))
            }
            return [SectionDialog.Section("Usage", rows)]
        }
        var dialog = SectionDialog(title: "Status", sections: sections(longNote: false))
        _ = dialog.handle(.down)
        _ = dialog.handle(.down)
        let before = drawnRows(dialog, width: 100, height: 40)
        let beforeFrame = frame(before)
        dialog.update(sections(longNote: true))
        let after = drawnRows(dialog, width: 100, height: 40)
        let afterFrame = frame(after)
        #expect(dialog.offset == 2)
        #expect(afterFrame.top == beforeFrame.top)
        #expect(after[afterFrame.top + 1] == before[beforeFrame.top + 1])
        #expect(afterFrame.bottom > beforeFrame.bottom) // the longer row really did grow the box
    }

    /// The Files key reference fits its rows like every other section window.
    @Test func filesKeysFitTheirRows() {
        let canvasRows = drawnRows(FilesScreen.navigationHelp(), width: 100, height: 40)
        let frame = frame(canvasRows)
        #expect(frame.bottom - frame.top + 1 <= 10)
        #expect(canvasRows[frame.bottom - 1].contains("Return to the session"))
        #expect(canvasRows.joined(separator: "\n").contains("Esc close"))
    }

    @Test func narrowStatusKeepsIdentifiersAndPathComponentsWhole() {
        let id = "83de42d6-e237-4b06-8f5f-093902cad287"
        let folder = "한국어 이름이 붙은 작업공간"
        let word = String(repeating: "한", count: 20)
        let dialog = SectionDialog(title: "Status", sections: [.init("Session", [
            .init("Session", id, wrapping: .words),
            .init("Title", "작업 \(word) 점검", wrapping: .words),
            .path("Working directory", "/\(String(repeating: "p", count: 36))/\(folder)/child"
                .decomposedStringWithCanonicalMapping),
        ])])
        let rows = drawnRows(dialog, width: 60, height: 20)
        #expect(rows.contains { $0.contains(id) })
        #expect(rows.contains { $0.contains(word) })
        // Swift string equality treats composed and decomposed Hangul as equal. Check what reaches the canvas.
        #expect(rows.contains { $0.range(of: "/\(folder)/child", options: .literal) != nil })
    }

    /// At 60 columns a long description wraps onto the rows below instead of being cut, and the close key stays in the hint.
    @Test func longDescriptionsWrapAtSixtyColumnsAndCloseStaysInTheHint() {
        let dialog = SectionDialog(title: "Keys", sections: [
            SectionDialog.Section("General", [SectionDialog.Row("Ctrl+D", "detach while a reply runs, else quit")]),
        ])
        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas)
        let text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("else quit"))
        #expect(text.contains("Esc close"))
    }
}
