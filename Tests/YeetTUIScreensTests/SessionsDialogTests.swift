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
}
