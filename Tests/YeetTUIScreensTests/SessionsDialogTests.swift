import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct SessionsDialogTests {
    private func item(_ id: String, _ title: String, workspace: String = "workspace", current: Bool = false) -> SessionsDialog.Item {
        SessionsDialog.Item(
            id: id, title: title, model: "claude-sonnet-5-5", updatedAt: SessionTimestamp(rfc3339: "2026-11-27T16:03:50Z")!,
            messageCount: 2, workspaceName: workspace, workspaceCurrent: current)
    }

    @Test func enterOpensTheHighlightedSessionAndTheLastRowStartsANewOne() {
        var dialog = SessionsDialog(items: [item("a", "First"), item("b", "Second")], currentSessionID: "b")
        // The highlight starts on the open session, so Enter opens it.
        #expect(dialog.handle(.enter) == .open("b"))
        // Moving past the last session lands on "+ New session".
        _ = dialog.handle(.down)
        #expect(dialog.handle(.enter) == .newSession)
    }

    @Test func slashSearchNarrowsTheRowsUntilEscLeavesTheSearch() {
        var dialog = SessionsDialog(items: [item("a", "Refresh the index"), item("b", "Empty session")], currentSessionID: nil)
        _ = dialog.handle(.character("/"))
        for character in "empty" { _ = dialog.handle(.character(character)) }
        #expect(dialog.filtered.map(\.id) == ["b"])
        // Esc leaves the search and keeps the filter; `q` then closes the picker.
        _ = dialog.handle(.escape)
        #expect(dialog.searching == false)
        #expect(dialog.filter == "empty")
        #expect(dialog.handle(.character("q")) == .close)
    }

    @Test func pastedSearchKeepsTheEndAndCountVisibleAndCanBeCleared() {
        var dialog = SessionsDialog(items: [item("a", "First")], currentSessionID: nil)
        _ = dialog.handle(.character("/"))
        _ = dialog.handle(.paste(String(repeating: "검색", count: 20) + "end\n"))
        var canvas = ScreenCanvas(width: 48, height: 16)
        dialog.draw(into: &canvas, now: Date())
        let text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("end▏"))
        #expect(text.contains("0/1"))
        #expect(text.contains("Ctrl+U"))
        #expect(!text.contains("Enter open"))
        _ = dialog.handle(.clearLine)
        #expect(dialog.filtered.map(\.id) == ["a"])
    }

    /// At 60 columns the footer drops optional hints from the end, and `q close` is still shown.
    @Test func footerKeepsTheCloseKeyAtSixtyColumns() {
        let dialog = SessionsDialog(items: [item("a", "First"), item("b", "Second")], currentSessionID: nil)
        var canvas = ScreenCanvas(width: 60, height: 20)
        dialog.draw(into: &canvas, now: Date())
        let text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("Enter open"))
        #expect(text.contains("q close"))
    }
}
