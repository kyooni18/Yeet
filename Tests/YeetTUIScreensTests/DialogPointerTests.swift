import Foundation
import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct DialogPointerTests {
    private func column(of label: String, in row: String) -> Int {
        row.distance(from: row.startIndex, to: row.range(of: label)!.lowerBound)
    }

    /// Hover and click use the same list geometry, and a section heading is not a click target.
    @Test func settingsHoverAndClickAgreeOnRows() throws {
        let snapshot = SettingsDialog.Snapshot(
            appearance: "auto", themeDark: "yeet", themeLight: "adwaita", reasoning: nil, openAIFlex: true,
            openAIKeyAvailable: true, model: "fake/m", contextLengthOverride: nil)
        var dialog = SettingsDialog(snapshot: snapshot)
        var canvas = ScreenCanvas(width: 100, height: 30)
        dialog.draw(into: &canvas)
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        let heading = try #require(rows.firstIndex { $0.contains("APPEARANCE") })
        #expect(dialog.hoverColumns(row: heading, column: 12, width: 100, height: 30) == nil)
        let row = try #require(rows.firstIndex { $0.contains("Manage memories") })
        let hit = try #require(dialog.hoverColumns(row: row, column: column(of: "Manage", in: rows[row]), width: 100, height: 30))
        #expect(hit == 10..<90)
        let clicked = dialog.click(row: row, column: hit.lowerBound, width: 100, height: 30)
        #expect(clicked)
        #expect(dialog.selectedID == "memories")
    }

    /// Model rows keep a shared name column, a right-aligned context column and compact token counts; a click selects
    /// the row under it.
    @Test func modelPickerAlignsContextAndClicksRows() throws {
        var dialog = ModelPickerDialog(items: [
            ModelPickerDialog.Item(id: "anthropic/claude-sonnet-4.5", contextLength: 200_000),
            ModelPickerDialog.Item(id: "openai/gpt-5.4", contextLength: 1_048_576),
            ModelPickerDialog.Item(id: "fake/m", contextLength: nil),
        ], current: "anthropic/claude-sonnet-4.5")
        var canvas = ScreenCanvas(width: 90, height: 24)
        dialog.draw(into: &canvas)
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        #expect(rows.contains { $0.contains("200K tokens") })
        #expect(rows.contains { $0.contains("1M tokens") })
        let tokenRows = rows.filter { $0.contains(" tokens") && $0.contains("│") }
        let ends = tokenRows.map { $0.distance(from: $0.startIndex, to: $0.range(of: " tokens")!.upperBound) }
        #expect(Set(ends).count == 1)
        let openai = try #require(rows.firstIndex { $0.contains("openai/gpt-5.4") })
        let column = column(of: "openai", in: rows[openai])
        #expect(dialog.hoverColumns(row: openai, column: column, width: 90, height: 24) != nil)
        let clicked = dialog.click(row: openai, column: column, width: 90, height: 24)
        #expect(clicked)
        #expect(dialog.selected == 1)
        #expect(dialog.handle(.enter) == .choose("openai/gpt-5.4"))
    }

    /// Palette details share one column, and the entry under the pointer is the entry a click selects.
    @Test func paletteAlignsDetailsAndClicksTheHoveredEntry() throws {
        var palette = CommandPalette(sessions: [("a", "Fix the layout bug")], models: ["claude/sonnet-4.5"])
        var canvas = ScreenCanvas(width: 100, height: 28)
        _ = palette.draw(into: &canvas)
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        let new = try #require(rows.first { $0.contains("Start a new conversation") })
        let settings = try #require(rows.first { $0.contains("open settings") })
        #expect(column(of: "Start", in: new) == column(of: "open settings", in: settings))
        let row = try #require(rows.firstIndex { $0.contains("open settings") })
        let column = column(of: "open settings", in: rows[row])
        #expect(palette.hoverColumns(row: row, column: column, width: 100, height: 28) != nil)
        let clicked = palette.click(row: row, column: column, width: 100, height: 28)
        #expect(clicked)
        #expect(palette.matches[palette.selected].title == "/settings")
    }

    /// The wheel moves lists and scrolls the Files and Diff panes like the arrow keys do.
    @Test func wheelMovesListsAndScrollsPanes() throws {
        var permissions = PermissionsDialog(policy: .unlimited)
        let up = permissions.handle(.wheelUp)
        #expect(up == .keep)
        #expect(permissions.selected == .balanced)
        let down = permissions.handle(.wheelDown)
        #expect(down == .keep)
        #expect(permissions.selected == .unlimited)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"] {
            FileManager.default.createFile(atPath: root.path + "/" + name, contents: Data())
        }
        var files = FilesScreen(workspace: root.path, git: GitSnapshot.load(workspace: root))
        files.handle(.wheelDown)
        #expect(files.selected?.name == "d.txt")
        files.handle(.wheelUp)
        #expect(files.selected?.name == "a.txt")

        var diff = DiffScreen(
            location: "~/Code", root: "/tmp/repo", paths: ["src/price.py"], statuses: [" M"],
            lines: ["diff --git a/src/price.py b/src/price.py", "@@ -1 +1 @@"] + (0..<40).map { "+\($0)" })
        let before = diff.canvas(width: 80, height: 20, now: Date(timeIntervalSince1970: 0), tabs: [])
        _ = diff.handle(.wheelDown, width: 80, height: 20)
        let after = diff.canvas(width: 80, height: 20, now: Date(timeIntervalSince1970: 0), tabs: [])
        let first = (4..<16).map { before.text(row: $0) }
        let second = (4..<16).map { after.text(row: $0) }
        #expect(first != second)
    }

    /// The prompt hints and the question options answer the same way their keys do.
    @Test func promptsTakeClicksOnTheirAnswerHintsAndOptions() throws {
        let permission = PermissionPromptDialog(request: PermissionRequest(
            id: "1", kind: "shell", target: "rm -rf build", operation: "recursive delete",
            reason: "Needs approval."))
        var canvas = ScreenCanvas(width: 80, height: 24)
        permission.draw(into: &canvas)
        let rows = (0..<canvas.height).map { canvas.text(row: $0) }
        let hintRow = try #require(rows.firstIndex { $0.contains("allow once") })
        let allowColumn = column(of: "allow once", in: rows[hintRow])
        #expect(permission.hoverColumns(row: hintRow, column: allowColumn, width: 80, height: 24) != nil)
        #expect(permission.click(row: hintRow, column: allowColumn, width: 80, height: 24) == .once)
        let denyColumn = column(of: "n deny", in: rows[hintRow])
        #expect(permission.click(row: hintRow, column: denyColumn, width: 80, height: 24) == .deny)

        let question = QuestionDialog(question: UserQuestion(
            id: "q", question: "Which?", options: ["SQLite", "PostgreSQL"], allowCustom: false))
        var qcanvas = ScreenCanvas(width: 80, height: 24)
        question.draw(into: &qcanvas)
        let qrows = (0..<qcanvas.height).map { qcanvas.text(row: $0) }
        let optionRow = try #require(qrows.firstIndex { $0.contains("PostgreSQL") })
        let optionColumn = column(of: "PostgreSQL", in: qrows[optionRow])
        #expect(question.hoverColumns(row: optionRow, column: optionColumn, width: 80, height: 24) != nil)
        #expect(question.click(row: optionRow, column: optionColumn, width: 80, height: 24) == 1)
    }
}
